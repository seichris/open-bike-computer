#if DEBUG
import Combine
import CoreLocation
import CryptoKit
import Foundation
import MapKit
import UIKit

enum BicinoReplayTarget {
    private static let shortIdentifier: String? = {
        let prefix = "--demo-bike-id="
        guard let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix(prefix) }) else {
            return nil
        }
        let identifier = argument.dropFirst(prefix.count).uppercased()
        guard identifier.utf8.count == 4,
              identifier.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) else {
            return nil
        }
        return identifier
    }()

    static func matches(_ candidate: String) -> Bool {
        candidate == shortIdentifier
    }

    static func observed(in line: Substring) -> Bool {
        guard let shortIdentifier else { return false }
        return line.contains("Observed Device \(shortIdentifier)")
    }
}

private enum SecureRendererBenchmarkControllerError: LocalizedError {
    case unavailable(String)
    case transportEnded(String)
    case invalidResponse(String)
    case httpStatus(Int, String?)
    case network(String, String, Int)
    case stopped

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .invalidResponse(let message),
             .transportEnded(let message):
            return message
        case .httpStatus(let status, let code):
            return "The secure device endpoint returned HTTP \(status)" +
                (code.map { " (\($0))" } ?? "") + "."
        case .network(let path, let domain, let code):
            return "The secure device request failed at /\(path) " +
                "(\(domain) \(code))."
        case .stopped:
            return "The secure renderer benchmark was stopped."
        }
    }
}

private final class SecureRendererBenchmarkHTTPClient: @unchecked Sendable {
    private static let tokenHeader = "X-BikeComputer-Transfer-Token"
    private let baseURL: URL
    private let token: String
    private let certificateSHA256: String
    private var session: URLSession?

    init?(deviceSession: DeviceTransferSession) {
        guard deviceSession.mode == .debug,
              deviceSession.secureTransferV1,
              let token = deviceSession.sessionToken,
              DeviceTransferSecurityPolicy.normalizedTransferToken(token) == token,
              DeviceTransferSecurityPolicy.validate(
                baseURL: deviceSession.baseURL,
                certificateSHA256: deviceSession.tlsCertificateSHA256,
                identityVersion: deviceSession.tlsIdentityVersion,
                transferGeneration: deviceSession.transferGeneration,
                secureTransferV1: deviceSession.secureTransferV1
              ) else { return nil }
        guard let session = Self.makeSession(
            baseURL: deviceSession.baseURL,
            certificateSHA256: deviceSession.tlsCertificateSHA256
        ) else { return nil }
        baseURL = deviceSession.baseURL
        self.token = token
        certificateSHA256 = deviceSession.tlsCertificateSHA256
        self.session = session
    }

    private static func makeSession(
        baseURL: URL,
        certificateSHA256: String
    ) -> URLSession? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.timeoutIntervalForRequest =
            SecureRendererBenchmarkHTTPPolicy.controlRequestTimeout
        configuration.timeoutIntervalForResource =
            SecureRendererBenchmarkHTTPPolicy.resourceTimeout
        configuration.waitsForConnectivity = false
        configuration.allowsCellularAccess = false
        return DeviceTransferPinnedSessionFactory.make(
            configuration: configuration,
            baseURL: baseURL,
            certificateSHA256: certificateSHA256
        )
    }

    func invalidate() {
        session?.invalidateAndCancel()
        session = nil
    }

    @discardableResult
    private func renewPinnedSession() -> Bool {
        session?.invalidateAndCancel()
        session = Self.makeSession(
            baseURL: baseURL,
            certificateSHA256: certificateSHA256
        )
        return session != nil
    }

    func wakeForScreenshot() async throws {
        _ = try await request(
            path: "device-debug/v1/display/wake",
            method: "POST",
            acceptedStatusCode: 202,
            maximumBytes: 4_096
        )
    }

    func pressBootForScreenshot() async throws {
        _ = try await request(
            path: "device-debug/v1/button/boot", method: "POST",
            acceptedStatusCode: 202, maximumBytes: 4_096)
    }

    func info() async throws -> RendererBenchmarkDeviceInfo {
        try await decodeJSON(
            RendererBenchmarkDeviceInfo.self,
            data: request(path: "device-debug/v1/info"),
            maximumBytes: 65_536,
            invalidMessage: "The device returned invalid benchmark identity."
        )
    }

    func metrics(
        timeoutInterval: TimeInterval =
            SecureRendererBenchmarkHTTPPolicy.controlRequestTimeout
    ) async throws -> RendererBenchmarkMetricsSnapshot {
        try await decodeJSON(
            RendererBenchmarkMetricsSnapshot.self,
            data: request(
                path: "device-debug/v1/metrics",
                timeoutInterval: timeoutInterval
            ),
            maximumBytes: 262_144,
            invalidMessage: "The device returned invalid renderer metrics."
        )
    }

    func beginWindow(
        profile: RendererBenchmarkProfile,
        runId: String,
        repeatNumber: Int,
        mapFixture: RendererBenchmarkMapFixtureIdentity,
        routeFixture: RendererBenchmarkRouteFixtureIdentity
    ) async throws -> UInt32 {
        return try await beginWindow(
            profileName: profile.wireName, runId: runId, repeatNumber: repeatNumber,
            mapFixture: mapFixture, routeFixture: routeFixture
        )
    }

    func beginWindow(
        profileName: String,
        runId: String,
        repeatNumber: Int,
        mapFixture: RendererBenchmarkMapFixtureIdentity,
        routeFixture: RendererBenchmarkRouteFixtureIdentity
    ) async throws -> UInt32 {
        let body = try RendererBenchmarkWindowWireContract.requestData(
            profile: profileName,
            runId: runId,
            repeatNumber: repeatNumber,
            mapFixture: mapFixture,
            routeFixture: routeFixture
        )
        let response = try await request(
            path: "device-debug/v1/metrics/window",
            method: "POST",
            body: body,
            acceptedStatusCode:
                RendererBenchmarkWindowWireContract.acceptedStatusCode,
            maximumBytes: 4_096
        )
        guard let response,
              let requestID = RendererBenchmarkWindowWireContract.requestID(
                from: response
              ) else {
            throw SecureRendererBenchmarkControllerError.invalidResponse(
                "The device returned an invalid benchmark-window response."
            )
        }
        return requestID
    }

    func frame(
        after sequence: UInt32,
        capturedAtOrAfter timestampMs: UInt32,
        timeoutInterval: TimeInterval =
            SecureRendererBenchmarkHTTPPolicy.frameRequestTimeout
    ) async throws -> (data: Data, camera: RendererCameraEvidence?)? {
        var camera: RendererCameraEvidence?
        let data = try await request(
            path: "device-debug/v1/frame",
            queryItems: [
                URLQueryItem(name: "after", value: String(sequence)),
                URLQueryItem(
                    name: "capturedAtOrAfter",
                    value: String(timestampMs)
                ),
            ],
            allowNoContent: true,
            maximumBytes: 1_048_576,
            timeoutInterval: timeoutInterval,
            responseObserver: { response in
                if let header = response.value(forHTTPHeaderField: "X-BikeComputer-Map-Camera") {
                    guard let decoded = RendererCameraEvidence.frameHeader(header) else {
                        throw SecureRendererBenchmarkControllerError.invalidResponse(
                            "The captured frame has invalid camera metadata."
                        )
                    }
                    camera = decoded
                }
            }
        )
        return data.map { ($0, camera) }
    }

    private func decodeJSON<T: Decodable>(
        _ type: T.Type,
        data: Data?,
        maximumBytes: Int,
        invalidMessage: String
    ) throws -> T {
        guard let data,
              !data.isEmpty,
              data.count <= maximumBytes,
              let value = try? JSONDecoder().decode(type, from: data) else {
            throw SecureRendererBenchmarkControllerError.invalidResponse(
                invalidMessage
            )
        }
        return value
    }

    private func request(
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String = "GET",
        body: Data? = nil,
        allowNoContent: Bool = false,
        acceptedStatusCode: Int = 200,
        maximumBytes: Int = 262_144,
        timeoutInterval: TimeInterval =
            SecureRendererBenchmarkHTTPPolicy.controlRequestTimeout,
        responseObserver: ((HTTPURLResponse) throws -> Void)? = nil
    ) async throws -> Data? {
        var components = URLComponents(
            url: baseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components?.url,
              url.scheme == "https",
              url.host == baseURL.host,
              url.port == baseURL.port else {
            throw SecureRendererBenchmarkControllerError.invalidResponse(
                "The secure device endpoint could not be constructed."
            )
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = timeoutInterval
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue(token, forHTTPHeaderField: Self.tokenHeader)
        SecureRendererBenchmarkHTTPPolicy.enableConnectionReuse(on: &request)
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            guard let session else {
                throw SecureRendererBenchmarkControllerError.unavailable(
                    "The in-memory pinned HTTPS session is unavailable."
                )
            }
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                throw SecureRendererBenchmarkControllerError.invalidResponse(
                    "The secure device endpoint returned no HTTP status."
                )
            }
            if allowNoContent, response.statusCode == 204 { return nil }
            guard response.statusCode == acceptedStatusCode else {
                throw SecureRendererBenchmarkControllerError.httpStatus(
                    response.statusCode,
                    Self.safeErrorCode(data)
                )
            }
            guard data.count <= maximumBytes else {
                throw SecureRendererBenchmarkControllerError.invalidResponse(
                    "The secure device response exceeded its size limit."
                )
            }
            try responseObserver?(response)
            return data
        } catch let error as SecureRendererBenchmarkControllerError {
            throw error
        } catch {
            let value = error as NSError
            let renewed = renewPinnedSession()
            print(
                "Secure renderer transport renewed path=/\(path) " +
                "domain=\(value.domain) code=\(value.code) " +
                "ready=\(renewed)"
            )
            throw SecureRendererBenchmarkControllerError.network(
                path,
                value.domain,
                value.code
            )
        }
    }

    private static func safeErrorCode(_ data: Data) -> String? {
        guard data.count <= 2_048,
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let error = object["error"] as? [String: Any],
              let code = error["code"] as? String,
              !code.isEmpty,
              code.utf8.count <= 64,
              code.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 95
              }) else { return nil }
        return code
    }
}

@MainActor
final class SecureRendererBenchmarkController: ObservableObject {
    static func benchmarkSingaporeBuildings(coordinator: BikeComputerCoordinator) async {
        let ble = coordinator.bleManager
        let transfer = DeviceTransferManager()
        let directory = URL.documentsDirectory.appendingPathComponent(
            "Singapore175Benchmark", isDirectory: true
        )
        let progressURL = directory.appendingPathComponent("progress.txt")
        var progress = ""
        func note(_ message: String) {
            progress += message + "\n"
            try? Data(progress.utf8).write(to: progressURL, options: .atomic)
        }

        var debugOpen = false
        var gpsOverride: UUID?
        let originalIdleTimer = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            if let gpsOverride {
                ble.clearRouteGeometry()
                ble.endDeviceGPSOverride(gpsOverride)
            }
            UIApplication.shared.isIdleTimerDisabled = originalIdleTimer
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            note("Waiting for the Singapore map on Bicino One")
            let mapID = "singapore-orchard-and-river-valley-b519d0c500"
            func ready() -> Bool {
                ble.isNavigationReady && ble.supportsRemoteDeviceDebug &&
                    ble.knownDevices.contains {
                        $0.deviceID == ble.activeDeviceID &&
                            BicinoReplayTarget.matches($0.shortIdentifier)
                    } && ble.mapTransferActiveMapId == mapID &&
                    ble.activeMapManifestReceipt.count == 64
            }
            for tick in 0..<40 {
                if ready() { break }
                if ble.isNavigationReady, tick % 4 == 0 {
                    _ = ble.requestMapTransferStatus()
                }
                try await Task.sleep(for: .seconds(1))
            }
            guard ready(), !coordinator.isNavigating,
                  let gpsLease = ble.beginDeviceGPSOverride() else {
                throw SecureRendererBenchmarkControllerError.unavailable(
                    "Bicino One must be connected with its Singapore map active and navigation idle."
                )
            }
            gpsOverride = gpsLease
            let map = RendererBenchmarkMapFixtureIdentity(
                id: mapID, sha256: ble.activeMapManifestReceipt
            )
            if let navigation = ble.deviceScreenConfigurationController.acknowledgedDocument?
                .instances.first(where: { $0.type == .mapPlusNavigation }),
               let width = navigation.mapProfile?.routeLineWidth {
                note("Map + Navigation route width: \(width) px")
            }

            let points = (0..<24).map { index in
                RendererBenchmarkPoint(
                    latitude: 1.30460 + Double(index) * 0.000071,
                    longitude: 103.83511 - Double(index) * 0.000050
                )
            }
            let fixture = RendererBenchmarkFixture(
                schema: 1, id: "orchard-visibility-benchmark",
                cadenceHz: 1, nominalSpeedMetersPerSecond: 9.6, points: points
            )
            let fixtureBytes = try JSONEncoder().encode(fixture)
            let digest = Data(SHA256.hash(data: fixtureBytes))
            let route = RendererBenchmarkRouteFixtureIdentity(
                id: fixture.id,
                sha256: digest.map { String(format: "%02x", $0) }.joined(),
                mode: "ios-fixture-1hz"
            )
            try fixtureBytes.write(to: directory.appendingPathComponent("fixture.json"), options: .atomic)
            guard let geometry = RendererBenchmarkRouteGeometry.data(fixture: fixture, sampleIndex: 0),
                  let first = points.first else {
                throw SecureRendererBenchmarkControllerError.invalidResponse("Invalid Singapore fixture.")
            }
            let heading = NavigationHeading.bearing(from: first.coordinate, to: points[1].coordinate)
            _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation]))
            let session = try await transfer.enterRemoteDebug(bleManager: ble) { note($0) }
            debugOpen = true
            guard let client = SecureRendererBenchmarkHTTPClient(deviceSession: session) else {
                throw SecureRendererBenchmarkControllerError.unavailable("The secure console is unavailable.")
            }
            defer { client.invalidate() }
            let info = try await client.info()
            guard info.target == "WAVESHARE_AMOLED_175",
                  info.firmware.gitSha.hasPrefix("371d85f2"),
                  info.width == 466, info.height == 466, info.viewRotation == 1 else {
                throw SecureRendererBenchmarkControllerError.invalidResponse(
                    "The expected 1.75 benchmark firmware is required."
                )
            }
            note("Firmware: \(info.firmware.gitSha.prefix(8))")
            try await client.wakeForScreenshot()
            guard ble.sendRouteGeometry(geometry),
                  ble.sendNavigationData("3|148|Orchard Road") else {
                throw SecureRendererBenchmarkControllerError.unavailable("The route could not be sent.")
            }

            var frameSequence: UInt32 = 0
            let modes = ["high", "visible-384", "visible-max", "visible-max", "visible-384", "high"]
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            for (runIndex, profile) in modes.enumerated() {
                note("Preparing \(profile) window \(runIndex + 1) of \(modes.count)")
                for _ in 0..<5 {
                    guard ble.sendGPSPosition(
                        lat: first.latitude, lon: first.longitude, heading: heading,
                        speedMetersPerSecond: 0, altitudeMeters: 8,
                        horizontalAccuracyMeters: 3, locationTimestamp: Date()
                    ) else {
                        throw SecureRendererBenchmarkControllerError.unavailable("Could not stage the start of the fixture.")
                    }
                    try await Task.sleep(for: .seconds(1))
                }
                let window = try await client.beginWindow(
                    profileName: profile, runId: "orchard-visibility-175",
                    repeatNumber: runIndex + 1, mapFixture: map, routeFixture: route
                )
                var active = false
                for _ in 0..<12 {
                    // The secure metrics endpoint has a 250 ms minimum interval.
                    try await Task.sleep(for: .milliseconds(850))
                    do {
                        let state = try await client.metrics()
                        if state.window.id == window, state.tuning.profile == profile {
                            active = true
                            break
                        }
                    } catch SecureRendererBenchmarkControllerError.httpStatus(429, _) {
                        continue
                    }
                }
                guard active else {
                    throw SecureRendererBenchmarkControllerError.invalidResponse(
                        "The measurement window did not activate."
                    )
                }
                let cadence = ContinuousClock()
                var nextFix = cadence.now
                for (index, point) in points.enumerated() {
                    let gps = DeviceGPSPacketBuilder.data(
                        lat: point.latitude, lon: point.longitude,
                        heading: DeviceGPSHeadingWirePolicy.heading(
                            heading,
                            supportsExplicitInvalidHeading: ble.supportsExplicitInvalidGPSHeading
                        ),
                        speedMetersPerSecond: fixture.nominalSpeedMetersPerSecond,
                        altitudeMeters: 8,
                        distanceTraveledMeters: Double(index) * fixture.nominalSpeedMetersPerSecond,
                        elapsedSeconds: Double(index),
                        routeRemainingMeters: Double(points.count - index) * fixture.nominalSpeedMetersPerSecond,
                        horizontalAccuracyMeters: 3,
                        locationTimestamp: Date(),
                        includeRideDetectionQuality: ble.supportsGPSPositionQualityV1
                    )
                    guard ble.sendRendererBenchmarkSample(
                        gpsPosition: gps, fixtureSHA256: digest,
                        sampleIndex: index, sampleCount: points.count, loop: UInt32(runIndex)
                    ) else {
                        throw SecureRendererBenchmarkControllerError.unavailable("Could not send the benchmark GPS sample.")
                    }
                    nextFix += .seconds(1)
                    try await cadence.sleep(until: nextFix)
                }
                try await Task.sleep(for: .milliseconds(250))
                let metrics = try await client.metrics()
                guard metrics.window.id == window, metrics.tuning.profile == profile else {
                    throw SecureRendererBenchmarkControllerError.invalidResponse("The measurement window changed.")
                }
                let name = "window-\(runIndex + 1)-\(profile)"
                try encoder.encode(metrics).write(
                    to: directory.appendingPathComponent(name + ".json"), options: .atomic
                )
                note("\(name): \(metrics.render.timings.total.count) renders, \(metrics.render.buildings.rendered) buildings, p95 \(metrics.render.timings.total.p95Ms) ms")

                // PNG export follows the metrics snapshot so TLS and framebuffer
                // copy costs do not become part of the measured window.
                if runIndex < 3 {
                    do {
                        if let frame = try await client.frame(
                            after: frameSequence,
                            capturedAtOrAfter: metrics.routeReplay.receivedAtMs
                        ) {
                            let decoded = try RendererBenchmarkFrameDecoder.decode(
                                frame.data, expectedPanelWidth: info.width,
                                expectedPanelHeight: info.height, rotationQuarters: info.viewRotation
                            )
                            frameSequence = decoded.sequence
                            if let png = pngData(decoded) {
                                try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
                            }
                        }
                    } catch {
                        note("PNG export unavailable for \(name): \(error.localizedDescription)")
                    }
                }
            }
            note("Benchmark complete")
        } catch {
            note("Benchmark failed: \(error.localizedDescription)")
        }
        if debugOpen {
            do {
                try await transfer.exitRemoteDebug(bleManager: ble)
                note("Debug session ended")
            } catch {
                note("Debug cleanup: \(error.localizedDescription)")
            }
        }
    }

    private struct SavedOrchardFixture: Decodable {
        let points: [[Double]]
        let routeLength: Double
        let offset: Double
        let distanceToManeuver: Double

        func makeRoute() throws -> NavigationRouteV1 {
            guard points.count > 2, points.allSatisfy({ $0.count == 2 }) else {
                throw NavigationRouteValidationError.insufficientGeometry
            }
            var coordinates = points.map { RouteCoordinateV1(latitude: $0[0], longitude: $0[1]) }
            guard let first = coordinates.first, let last = coordinates.last,
                  let bounds = RouteBoundsV1.enclosing(coordinates) else {
                throw NavigationRouteValidationError.invalidBounds
            }
            let cumulative = NavigationGeometryV1.cumulativeDistances(for: coordinates)
            let turn = offset + distanceToManeuver
            guard let index = cumulative.firstIndex(where: { $0 > turn }),
                  index > 0 else { throw NavigationRouteValidationError.invalidDistance }
            let a = coordinates[index-1], b = coordinates[index]
            let elapsed = (turn - cumulative[index-1]) / (cumulative[index] - cumulative[index-1])
            coordinates.insert(
                RouteCoordinateV1(latitude: a.latitude + elapsed * (b.latitude-a.latitude),
                                  longitude: a.longitude + elapsed * (b.longitude-a.longitude)),
                at: index
            )
            let route = NavigationRouteV1(
                id: UUID(), revision: 1, provider: RouteProviderPolicyV1.mapKit,
                localeIdentifier: "en_SG", transportType: .cycling,
                source: RouteEndpointV1(coordinate: first, label: "Orchard"),
                destination: RouteEndpointV1(coordinate: last, label: "Dempsey Hill"),
                bounds: bounds, distanceMeters: routeLength, expectedTravelTimeSeconds: nil,
                name: "Orchard replay", points: coordinates, steps: [
                    .init(id: 1, geometryStartIndex: 0, geometryEndIndex: index,
                          instruction: "Turn right onto Orchard Road", maneuver: .right,
                          distanceMeters: turn),
                    .init(id: 2, geometryStartIndex: index, geometryEndIndex: coordinates.count-1,
                          instruction: "Continue toward Dempsey Hill", maneuver: .straight,
                          distanceMeters: routeLength-turn)
                ], normalizationVersion: MapKitRouteAdapter.normalizationVersion
            )
            try route.validate()
            return route
        }
    }

    private struct OrchardEdgeRoutes {
        let original: NavigationRouteV1
        let sharp: NavigationRouteV1
        let replacement: NavigationRouteV1

        init(original: NavigationRouteV1) throws {
            self.original = original
            let start = original.points[0]
            let junction = original.points[1]
            let east = (junction.longitude - start.longitude) * cos(start.latitude * .pi / 180)
            let north = junction.latitude - start.latitude
            let approach = atan2(east, north) * 180 / .pi
            func offset(_ from: RouteCoordinateV1, meters: Double, heading: Double) -> RouteCoordinateV1 {
                let radians = heading * .pi / 180
                let lat = meters * cos(radians) / 111_195
                let lon = meters * sin(radians) / (111_195 * cos(from.latitude * .pi / 180))
                return RouteCoordinateV1(latitude: from.latitude + lat, longitude: from.longitude + lon)
            }
            func makeRoute(_ name: String, _ points: [RouteCoordinateV1],
                           instruction: String, right: Bool) throws -> NavigationRouteV1 {
                let distances = NavigationGeometryV1.cumulativeDistances(for: points)
                guard let bounds = RouteBoundsV1.enclosing(points), let total = distances.last else {
                    throw NavigationRouteValidationError.invalidBounds
                }
                let route = NavigationRouteV1(
                    id: UUID(), revision: 1, provider: original.provider,
                    localeIdentifier: "en_SG", transportType: .cycling,
                    source: RouteEndpointV1(coordinate: points[0], label: "Orchard"),
                    destination: RouteEndpointV1(coordinate: points[points.count - 1], label: name),
                    bounds: bounds, distanceMeters: total, expectedTravelTimeSeconds: nil,
                    name: name, points: points, steps: [
                        .init(id: 1, geometryStartIndex: 0, geometryEndIndex: 2,
                              instruction: instruction, maneuver: right ? .right : .left,
                              distanceMeters: distances[2]),
                        .init(id: 2, geometryStartIndex: 2, geometryEndIndex: points.count - 1,
                              instruction: "Continue on the replay route", maneuver: .straight,
                              distanceMeters: total - distances[2])
                    ], normalizationVersion: original.normalizationVersion
                )
                try route.validate()
                return route
            }
            let chamfer = offset(junction, meters: 2.8, heading: approach)
            let sharpExitVertex = offset(chamfer, meters: 5.7, heading: approach + 110)
            let sharpEnd = offset(sharpExitVertex, meters: 300, heading: approach + 123)
            sharp = try makeRoute("Orchard sharp turn", [start, junction, chamfer, sharpExitVertex, sharpEnd],
                                  instruction: "Turn sharply right", right: true)

            let newJunction = offset(junction, meters: 18, heading: approach)
            let newExit = offset(newJunction, meters: 60, heading: approach - 75)
            let rerouteEnd = offset(newExit, meters: 220, heading: approach - 75)
            replacement = try makeRoute("Orchard alternate", [start, junction, newJunction, newExit, rerouteEnd],
                                         instruction: "Turn left onto the alternate route", right: false)
        }
    }

    static func captureSingaporeDemo(
        coordinator: BikeComputerCoordinator,
        expectedMapID: String = "singapore-orchard-and-river-valley-b519d0c500",
        widerCapture: Bool = false,
        closeZoom: Bool = false,
        forwardOrchard: Bool = false,
        zoomLevel: UInt8 = 1,
        exportOrchardFixture: Bool = false,
        recordRide: Bool = false,
        rideStartMeters: Double? = nil,
        rideTail: Bool = false,
        mapDesignProfile: String? = nil,
        mapDesignRestoreZoom: UInt8? = nil,
        mapDesignTransport: String? = nil
    ) async {
        let ble = coordinator.bleManager
        let transfer = DeviceTransferManager()
        guard let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first else { return }
        let panelVideo = mapDesignTransport == "panel-video"
        let deviceProbeBLE = mapDesignTransport == "fixed-probe-ble"
        let deviceProbe = mapDesignTransport == "fixed-probe" || deviceProbeBLE
        let fixedCamera = mapDesignTransport == "fixed" || deviceProbe
        let cameraTrial = mapDesignTransport.flatMap(OrchardCameraTrial.init(rawValue:))
        let cameraMissesOnly = mapDesignTransport == "moving-miss-only-ble"
        let cameraEdges = mapDesignTransport == "moving-edge-ble"
        let cameraDeadlines = mapDesignTransport == "moving-deadline-ble"
        let cameraBrakeAndLate = mapDesignTransport == "moving-brake-late-ble"
        let cameraNoisyWrongExit = mapDesignTransport == "moving-noisy-wrong-ble"
        let cameraSharperWrongFork = mapDesignTransport == "moving-sharper-fork-ble"
        let cameraMatrixBLE = mapDesignTransport == "moving-matrix-ble" || cameraMissesOnly ||
            cameraEdges || cameraDeadlines || cameraBrakeAndLate || cameraNoisyWrongExit || cameraSharperWrongFork
        let cameraMatrix = mapDesignTransport == "moving-matrix" || cameraMatrixBLE
        let folder: String
        if panelVideo {
            folder = "Singapore175PanelVideo"
        } else if deviceProbe {
            folder = "Singapore175OrchardProbe"
        } else if fixedCamera {
            folder = "Singapore175FixedCamera-\(zoomLevel)"
        } else if cameraMatrix {
            let suffix = cameraSharperWrongFork ? "-sharper-fork-ble" : cameraNoisyWrongExit ? "-noisy-wrong-ble" :
                (cameraBrakeAndLate ? "-brake-late-ble" : (cameraDeadlines ? "-deadline-ble" :
                    (cameraEdges ? "-edge-ble" : (cameraMissesOnly ? "-miss-ble" : (cameraMatrixBLE ? "-ble" : "")))))
            folder = "Singapore175CameraMatrix-\(zoomLevel)\(suffix)"
        } else if let cameraTrial, let mapDesignProfile {
            folder = "Singapore175CameraAB-\(mapDesignProfile)-\(zoomLevel)-\(cameraTrial.rawValue)"
        } else if let mapDesignProfile {
            folder = "Singapore175MapReplay-\(mapDesignProfile)-\(zoomLevel)"
        } else if exportOrchardFixture {
            folder = "Singapore175OrchardFixture"
        } else if rideTail {
            folder = "Singapore175ForwardRideTail"
        } else if recordRide {
            folder = rideStartMeters == nil ? "Singapore175ForwardRideDense" : "Singapore175ForwardResume13Final"
        } else if forwardOrchard {
            folder = zoomLevel == 2 ? "Singapore175ForwardZoom2" : "Singapore175ForwardDemo"
        } else {
            folder = closeZoom ? "Singapore175Zoom1Demo" : (widerCapture ? "Singapore175WideDemo" : "Singapore175Demo")
        }
        let directory = documents.appendingPathComponent(folder, isDirectory: true)
        let progressURL = directory.appendingPathComponent("progress.txt")
        var progress = ""
        func note(_ message: String) {
            progress += message + "\n"
            try? Data(progress.utf8).write(to: progressURL, options: .atomic)
        }

        var startedNavigation = false
        var openedDebug = false
        var originalOrientation: (id: UInt32, rotation: UInt8)?
        let screenSettings = ble.deviceScreenConfigurationController
        let wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            if startedNavigation {
                coordinator.stopNavigation()
            }
            UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            note("Waiting for Bicino One and the Orchard Road position")
            let orchard = CLLocation(latitude: 1.30428, longitude: 103.83121)
            let mapID = expectedMapID
            func isDemoBike() -> Bool {
                ble.knownDevices.contains {
                    $0.deviceID == ble.activeDeviceID && BicinoReplayTarget.matches($0.shortIdentifier)
                }
            }
            func isInSingapore() -> Bool {
                if mapDesignProfile != nil { return true } // This replay always starts at the public Orchard fixture.
                return coordinator.currentLocation.map { $0.distance(from: orchard) < 800 } ?? false
            }
            func isReplayTransportReady() -> Bool {
                if panelVideo || cameraMatrixBLE || deviceProbeBLE {
                    return ble.supportsRendererDiagnostics
                }
                return ble.supportsRemoteDeviceDebug
            }
            for tick in 0..<(exportOrchardFixture ? 0 : 40) {
                if ble.isNavigationReady, isReplayTransportReady(), isDemoBike(),
                   ble.mapTransferActiveMapId == mapID,
                   ble.activeMapManifestReceipt.count == 64, isInSingapore() {
                    break
                }
                if ble.isNavigationReady, tick % 4 == 0 {
                    if !isReplayTransportReady() {
                        _ = ble.requestDeviceCapabilities()
                    }
                    _ = ble.requestMapTransferStatus()
                }
                try await Task.sleep(for: .seconds(1))
            }
            guard (exportOrchardFixture || (ble.isNavigationReady && isDemoBike() && isReplayTransportReady() &&
                  ble.mapTransferActiveMapId == mapID &&
                  ble.activeMapManifestReceipt.count == 64 && isInSingapore())),
                  !coordinator.isNavigating else {
                note("Readiness: bike=\(isDemoBike()) BLE ready=\(ble.isNavigationReady) transport ready=\(isReplayTransportReady()) BLE diagnostics=\(ble.supportsRendererDiagnostics) Wi-Fi debug=\(ble.supportsRemoteDeviceDebug) map=\(ble.mapTransferActiveMapId == mapID) receipt=\(ble.activeMapManifestReceipt.count) location=\(isInSingapore()) navigating=\(coordinator.isNavigating)")
                throw SecureRendererBenchmarkControllerError.unavailable(
                    "The expected 1.75, Singapore map, location, and idle navigation are required."
                )
            }
            let map = RendererBenchmarkMapFixtureIdentity(
                id: ble.mapTransferActiveMapId,
                sha256: ble.activeMapManifestReceipt
            )

            let settings = ble.deviceScreenConfigurationController
            if closeZoom && !exportOrchardFixture {
                var retriedSnapshot = false
                for _ in 0..<80 {
                    if settings.state == .ready, settings.acknowledgedDocument != nil {
                        break
                    }
                    if case .failed = settings.state, !retriedSnapshot {
                        settings.requestSnapshot()
                        retriedSnapshot = true
                    }
                    try await Task.sleep(for: .milliseconds(500))
                }
                guard settings.state == .ready,
                      var screen = settings.acknowledgedDocument?.instances.first(where: { $0.type == .mapPlusNavigation }),
                      var profile = screen.mapProfile,
                      settings.draft == settings.acknowledgedDocument else {
                    throw SecureRendererBenchmarkControllerError.unavailable(
                        "Cannot confirm this Bicino’s current map profile. Screen settings: \(settings.state).")
                }
                note("Original Map + Navigation: zoom \(profile.zoomLevel), route \(profile.routeLineWidth) px")
                let courseUp = UInt8(1)
                if forwardOrchard, profile.rotationMode != courseUp {
                    originalOrientation = (screen.id, profile.rotationMode)
                }
                if profile.zoomLevel != zoomLevel || originalOrientation != nil ||
                    (mapDesignProfile != nil && (profile.labelDensity != 3 || profile.routeLineWidth != 14)) {
                    profile.zoomLevel = zoomLevel
                    if mapDesignProfile != nil {
                        profile.labelDensity = 3
                        profile.routeLineWidth = 14
                    }
                    if forwardOrchard { profile.rotationMode = courseUp }
                    screen.mapProfile = profile
                    settings.update(instance: screen)
                    settings.save()
                    for _ in 0..<((fixedCamera || cameraMatrix) ? 60 : 18) {
                        if let acknowledged = settings.acknowledgedDocument?
                            .instances.first(where: { $0.id == screen.id })?.mapProfile,
                           acknowledged.zoomLevel == zoomLevel,
                           acknowledged.routeLineWidth == 14,
                           !forwardOrchard || acknowledged.rotationMode == courseUp,
                           mapDesignProfile == nil || acknowledged.labelDensity == 3 {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(500))
                    }
                }
                guard let confirmed = settings.acknowledgedDocument?
                        .instances.first(where: { $0.id == screen.id })?.mapProfile,
                      confirmed.zoomLevel == zoomLevel, confirmed.routeLineWidth == 14,
                      !forwardOrchard || confirmed.rotationMode == courseUp,
                      mapDesignProfile == nil || confirmed.labelDensity == 3 else {
                    if let latest = settings.acknowledgedDocument?.instances.first(where: { $0.id == screen.id })?.mapProfile {
                        note("Acknowledged profile: zoom \(latest.zoomLevel), route \(latest.routeLineWidth) px, rotation \(latest.rotationMode), label density \(latest.labelDensity)")
                    }
                    throw SecureRendererBenchmarkControllerError.unavailable("Zoom \(zoomLevel) and the 14 px route were not both confirmed by Bicino One.")
                }
                note("Map + Navigation zoom confirmed: \(confirmed.zoomLevel)")
                if forwardOrchard { note("Course Up confirmed") }
            }
            if let navigation = settings.acknowledgedDocument?
                .instances.first(where: { $0.type == .mapPlusNavigation }),
               let width = navigation.mapProfile?.routeLineWidth {
                note("Map + Navigation route width: \(width) px")
            }
            var savedReplay: SavedOrchardFixture?
            var savedReplayDigest: String?
            if mapDesignProfile != nil {
                let raw = try Data(contentsOf: documents.appendingPathComponent("orchard-exact-route.json"))
                let fixture = try JSONDecoder().decode(SavedOrchardFixture.self, from: raw)
                try coordinator.startLocalMapDesignReplay(fixture.makeRoute())
                savedReplay = fixture
                let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
                savedReplayDigest = digest
                note("Loaded saved Orchard route, SHA-256 \(digest)")
            } else {
                note(closeZoom ? "Planning a longer route to Dempsey Hill" : "Planning an Orchard Boulevard ride")
                let fixtureLocation = MKMapItem(placemark: MKPlacemark(coordinate:
                    CLLocationCoordinate2D(latitude: 1.30428, longitude: 103.83121)))
                coordinator.startNavigation(
                    from: exportOrchardFixture || mapDesignProfile != nil ? .mapItem(fixtureLocation) : .currentLocation,
                    to: .query(closeZoom ? "Dempsey Hill, Singapore" : "Artyzen Singapore, Singapore"),
                    transportType: RouteTransportTypes.cycling,
                    isTestMode: true
                )
            }
            for _ in 0..<20 where !coordinator.isNavigating {
                try await Task.sleep(for: .seconds(1))
            }
            guard coordinator.isNavigating else {
                throw SecureRendererBenchmarkControllerError.unavailable(
                    "The Singapore demo route did not start."
                )
            }
            startedNavigation = true
            if forwardOrchard {
                if let rideStartMeters {
                    guard coordinator.prepareForwardOrchardResume(to: rideStartMeters) else {
                        throw SecureRendererBenchmarkControllerError.unavailable("The Orchard lead-in could not start.")
                    }
                    note("Replaying the Orchard lead-in before the continuation")
                    for _ in 0..<(rideTail ? 180 : 80) where !coordinator.isForwardOrchardResumeReady {
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    guard coordinator.isForwardOrchardResumeReady else {
                        throw SecureRendererBenchmarkControllerError.unavailable("The Orchard lead-in did not finish.")
                    }
                    note("Resume at \(Int(rideStartMeters.rounded())) m, in \(coordinator.distanceToManeuver) m")
                } else {
                    let startOffset = cameraTrial == nil && !cameraMatrix ? savedReplay?.offset : 15.0
                    guard let pose = coordinator.holdForwardOrchardDemoPose(atDistanceMeters: startOffset) else {
                        throw SecureRendererBenchmarkControllerError.unavailable("No straight Orchard segment on this route.")
                    }
                    note("Pinned to a straight Orchard section at \(pose.offset) m, bearing \(pose.heading)°")
                    if exportOrchardFixture {
                        guard let route = coordinator.routeAheadForPlaceSearch(),
                              let apple = coordinator.currentRoute else {
                            throw SecureRendererBenchmarkControllerError.unavailable("The Orchard fixture route is unavailable.")
                        }
                        let fixture: [String: Any] = [
                            "latitude": pose.coordinate.latitude, "longitude": pose.coordinate.longitude,
                            "bearing": pose.heading, "offset": pose.offset, "routeLength": apple.distance,
                            "distanceToManeuver": coordinator.distanceToManeuver,
                            "points": route.points.map { [$0.latitude, $0.longitude] },
                            "zoom": zoomLevel, "routeWidth": 14
                        ]
                        let json = try JSONSerialization.data(withJSONObject: fixture, options: [.prettyPrinted, .sortedKeys])
                        try json.write(to: directory.appendingPathComponent("orchard-route.json"), options: .atomic)
                        note("Exported Orchard fixture")
                        return
                    }
                }
            }
            if let distance = coordinator.currentRoute?.distance {
                note("Planned route length: \(Int(distance.rounded())) m")
            }
            _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation]))
            if panelVideo {
                let signal = directory.appendingPathComponent("start.request")
                if FileManager.default.fileExists(atPath: signal.path) {
                    try FileManager.default.removeItem(at: signal)
                }
                note("Panel video ready")
                var started = false
                for _ in 0..<180 {
                    if FileManager.default.fileExists(atPath: signal.path) {
                        try FileManager.default.removeItem(at: signal)
                        started = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
                guard started, ble.isNavigationReady else {
                    throw SecureRendererBenchmarkControllerError.unavailable(
                        "The panel recording did not start on the connected device.")
                }
                coordinator.startForwardOrchardDemoRide(speed: 5.5)
                note("Panel video ride started ms=\(Int64(Date().timeIntervalSince1970 * 1000))")
                try await Task.sleep(for: .seconds(24))
                note("Panel video ride ended ms=\(Int64(Date().timeIntervalSince1970 * 1000))")
            } else if deviceProbeBLE {
                let digest = Data(SHA256.hash(data: Data("orchard-capture-route".utf8)))
                let sent = ble.beginRendererBenchmarkWindow(
                    profile: .current, repeatNumber: 1, runNonce: UInt64.random(in: 1...UInt64.max),
                    fixtureSHA256: digest, fixtureID: "orchard-capture-route", replayProfile: 4)
                guard sent else {
                    throw SecureRendererBenchmarkControllerError.unavailable("The Bluetooth probe window could not start.")
                }
                note("BLE probe route active")
                let signal = directory.appendingPathComponent("ble-finish.request")
                for _ in 0..<160 {
                    if FileManager.default.fileExists(atPath: signal.path) {
                        try FileManager.default.removeItem(at: signal)
                        break
                    }
                    try await Task.sleep(for: .milliseconds(500))
                }
                _ = ble.beginRendererBenchmarkWindow(
                    profile: .current, repeatNumber: 1, runNonce: UInt64.random(in: 1...UInt64.max),
                    fixtureSHA256: digest, fixtureID: "orchard-capture-route")
            } else if cameraMatrixBLE {
                guard let hash = savedReplayDigest, let savedReplay else {
                    throw SecureRendererBenchmarkControllerError.unavailable("The saved Orchard route digest is missing.")
                }
                let route = RendererBenchmarkRouteFixtureIdentity(
                    id: "orchard-capture-route", sha256: hash, mode: "ordinary-ble-1hz")
                let edgeRoutes = cameraEdges || cameraDeadlines || cameraBrakeAndLate
                    ? try OrchardEdgeRoutes(original: savedReplay.makeRoute()) : nil
                try await recordOrchardCameraMatrix(
                    coordinator: coordinator, client: nil, map: map, route: route,
                    zoom: zoomLevel, directory: directory, missedOnly: cameraMissesOnly,
                    edgeRoutes: edgeRoutes, deadlineFixtures: cameraDeadlines,
                    brakingAndLate: cameraBrakeAndLate, noisyWrongExit: cameraNoisyWrongExit,
                    sharperForkRoute: cameraSharperWrongFork ? try savedReplay.makeRoute() : nil, note: note)
            } else if let mapDesignProfile,
               mapDesignTransport == "ble" {
                try await recordMapDesignBLEReplay(
                    coordinator: coordinator, profile: mapDesignProfile,
                    directory: directory, note: note)
            } else {
                let lanCredentials = mapDesignProfile == nil ? nil : RemoteDebugLANCredentialStore().load()
                let session = try await transfer.enterRemoteDebug(
                    bleManager: ble, lanCredentials: lanCredentials
                ) { note($0) }
                openedDebug = true
                guard let client = SecureRendererBenchmarkHTTPClient(deviceSession: session) else {
                    throw SecureRendererBenchmarkControllerError.unavailable("The secure console is unavailable.")
                }
                defer { client.invalidate() }

                let info = try await client.info()
                guard info.target == "WAVESHARE_AMOLED_175", info.width == 466, info.height == 466,
                      info.viewRotation == 1 else {
                    throw SecureRendererBenchmarkControllerError.invalidResponse("Unexpected screenshot target.")
                }
                note("Firmware: \(info.firmware.gitSha.prefix(8))")
                try await client.wakeForScreenshot()
                let route = RendererBenchmarkRouteFixtureIdentity(
                    id: "orchard-capture-route",
                    sha256: savedReplayDigest ?? "c00181ac143b736bc43f304ec08f7e90a2f7da6aed76a1a77f2c8d3d87b44f81",
                    mode: "ordinary-ble-1hz"
                )
                if deviceProbe {
                    try await probeOrchardScreenTransitions(
                        client: client, info: info, map: map, route: route,
                        ble: ble, directory: directory, note: note)
                } else if fixedCamera {
                    try await recordFixedOrchard(
                        client: client, info: info, map: map, route: route,
                        ble: ble, directory: directory, note: note)
                } else if cameraMatrix {
                    try await recordOrchardCameraMatrix(
                        coordinator: coordinator, client: client, map: map, route: route,
                        zoom: zoomLevel, directory: directory, note: note)
                } else {
                    let densityProfile = mapDesignProfile ?? (widerCapture ? "visible-max" : "high")
                    let window = try await client.beginWindow(
                        profileName: densityProfile,
                        runId: "singapore-orchard-demo",
                        repeatNumber: 1,
                        mapFixture: map,
                        routeFixture: route
                    )
                    if recordRide {
                        var floor: UInt32?
                        for _ in 0..<(mapDesignProfile == nil ? 12 : 40) {
                            if let metrics = try? await client.metrics(),
                               metrics.window.id == window,
                               metrics.tuning.profile == densityProfile,
                               metrics.render.jobs.published > 0,
                               metrics.render.buildings.extruded > 0 {
                                floor = mapDesignProfile == nil ? metrics.window.startedAtMs : metrics.timestampMs
                                break
                            }
                            try await Task.sleep(for: .seconds(1))
                        }
                        guard let floor else {
                            throw SecureRendererBenchmarkControllerError.unavailable("The Orchard render did not settle.")
                        }
                        if let cameraTrial {
                            try await driveOrchardCameraTrial(
                                cameraTrial, coordinator: coordinator, window: window,
                                zoom: zoomLevel, profile: densityProfile, routeHash: route.sha256,
                                directory: directory, note: note)
                        } else {
                            try await recordSingaporeRide(
                                coordinator: coordinator, client: client, info: info,
                                directory: directory, captureFloorMs: floor,
                                captureDurationMs: mapDesignProfile != nil ? 24_000 : (rideTail ? 27_000 : 90_000),
                                note: note)
                        }
                        if mapDesignProfile != nil {
                            let metrics = try await client.metrics()
                            guard metrics.window.id == window, metrics.tuning.profile == densityProfile else {
                                throw SecureRendererBenchmarkControllerError.invalidResponse("The renderer window changed during capture.")
                            }
                            try JSONEncoder().encode(metrics).write(
                                to: directory.appendingPathComponent("metrics.json"), options: .atomic)
                            note("Saved renderer metrics")
                        }
                    } else {
                        var sequence: UInt32 = 0
                        var captures = 0
                        for sample in 1...(forwardOrchard ? 9 : (widerCapture ? 14 : 8)) {
                            try await Task.sleep(for: .seconds(sample == 1 ? 2 : 4))
                            guard coordinator.isNavigating else { break }
                            let metrics = try await client.metrics()
                            guard metrics.window.id == window, metrics.tuning.profile == densityProfile,
                                  metrics.render.timings.total.count > 0,
                                  metrics.render.buildings.extruded > 0 else {
                                note("Sample \(sample) is waiting for a 3D render")
                                continue
                            }
                            let frameResult: (data: Data, camera: RendererCameraEvidence?)?
                            do {
                                frameResult = try await client.frame(
                                    after: sequence, capturedAtOrAfter: forwardOrchard ? metrics.window.startedAtMs : 0)
                            } catch {
                                guard forwardOrchard else { throw error }
                                note("Sample \(sample): frame request will retry")
                                continue
                            }
                            guard let frame = frameResult else { continue }
                            let decoded = try RendererBenchmarkFrameDecoder.decode(
                                frame.data,
                                expectedPanelWidth: info.width,
                                expectedPanelHeight: info.height,
                                rotationQuarters: info.viewRotation
                            )
                            sequence = decoded.sequence
                            guard let png = pngData(decoded) else { continue }
                            let name = "sample-\(sample).png"
                            try png.write(to: directory.appendingPathComponent(name), options: .atomic)
                            if widerCapture {
                                let evidence = try JSONEncoder().encode(metrics)
                                try evidence.write(to: directory.appendingPathComponent("sample-\(sample).json"), options: .atomic)
                            }
                            let buildings = metrics.render.buildings
                            note("\(name) \(buildings.extruded) extruded \(buildings.rendered) drawn of \(buildings.candidates) candidates")
                            if let camera = frame.camera, forwardOrchard {
                                note("Camera heading \(camera.displayedBearingTenths) tenths; arrow angle \(camera.markerAngleTenths) tenths")
                            }
                            captures += 1
                            if forwardOrchard && captures >= 4 { break }
                        }
                        note("Samples complete")
                    }
                }
            }
        } catch {
            note("Capture failed: \(error.localizedDescription)")
        }
        if openedDebug {
            do {
                try await transfer.exitRemoteDebug(bleManager: ble)
                note("Debug session ended")
            } catch {
                note("Debug cleanup: \(error.localizedDescription)")
            }
        }
        if let instance = screenSettings.acknowledgedDocument?.instances.first(where: {
            $0.type == .mapPlusNavigation && (originalOrientation == nil || $0.id == originalOrientation?.id)
        }), let current = instance.mapProfile {
            let rotation = originalOrientation?.rotation ?? current.rotationMode
            let restoredZoom = mapDesignRestoreZoom ?? current.zoomLevel
            if current.rotationMode != rotation || current.zoomLevel != restoredZoom {
                var screen = instance
                var profile = current
                profile.rotationMode = rotation
                profile.zoomLevel = restoredZoom
                screen.mapProfile = profile
                screenSettings.update(instance: screen)
                screenSettings.save()
                for _ in 0..<18 {
                    if let applied = screenSettings.acknowledgedDocument?.instances
                        .first(where: { $0.id == screen.id })?.mapProfile,
                       applied.rotationMode == rotation, applied.zoomLevel == restoredZoom {
                        note("Map camera restored to zoom \(restoredZoom)")
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        }
        if mapDesignProfile != nil { note("Replay cleanup complete") }
    }

    private static func probeOrchardScreenTransitions(
        client: SecureRendererBenchmarkHTTPClient,
        info: RendererBenchmarkDeviceInfo,
        map: RendererBenchmarkMapFixtureIdentity,
        route: RendererBenchmarkRouteFixtureIdentity,
        ble: BLEManager,
        directory: URL,
        note: (String) -> Void
    ) async throws {
        let encoder = JSONEncoder()
        let fileManager = FileManager.default
        func awaitSignal(_ name: String, seconds: Int) async throws {
            let signal = directory.appendingPathComponent(name)
            for _ in 0..<seconds * 4 {
                if fileManager.fileExists(atPath: signal.path) {
                    try fileManager.removeItem(at: signal)
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw SecureRendererBenchmarkControllerError.unavailable("Did not receive \(name).")
        }
        let window = try await client.beginWindow(
            profileName: "design-night", runId: "orchard-screen-probe",
            repeatNumber: 1, mapFixture: map, routeFixture: route)
        var initial: RendererBenchmarkMetricsSnapshot?
        for _ in 0..<35 {
            if let sample = try? await client.metrics(), sample.window.id == window,
               sample.render.jobs.published > 0, (sample.render.visibleRouteMaskBytes ?? 0) > 0 {
                initial = sample
                break
            }
            try await Task.sleep(for: .seconds(1))
        }
        guard let initial else {
            throw SecureRendererBenchmarkControllerError.unavailable("The route mask did not publish.")
        }
        try encoder.encode(initial).write(to: directory.appendingPathComponent("on-map.json"), options: .atomic)
        note("Probe on-map ready")
        try await awaitSignal("leave-map.request", seconds: 65)
        let enabled = ble.deviceScreenConfigurationController.acknowledgedDocument?.instances.filter(\.enabled) ?? []
        let nonMapTypes: Set<RideBLEScreenTypeV1> = [.navigation, .rideStats, .batteryStatus, .elevation, .worldRadio]
        guard let start = enabled.firstIndex(where: { $0.type == .mapPlusNavigation }),
              let steps = (1..<enabled.count).first(where: {
                  nonMapTypes.contains(enabled[(start + $0) % enabled.count].type)
              }) else {
            throw SecureRendererBenchmarkControllerError.unavailable("No configured screen without a map is available.")
        }
        let beforeLeave = try await client.metrics()
        try encoder.encode(beforeLeave).write(
            to: directory.appendingPathComponent("before-leave.json"), options: .atomic)
        for _ in 0..<steps {
            try await client.pressBootForScreenshot()
            try await Task.sleep(for: .milliseconds(450))
        }
        note("BOOT cycled to configured \(enabled[(start + steps) % enabled.count].type)")
        func restore() async throws {
            for _ in steps..<enabled.count {
                try await client.pressBootForScreenshot()
                try await Task.sleep(for: .milliseconds(450))
            }
        }
        do {
            var offMap: [RendererBenchmarkMetricsSnapshot] = []
            for _ in 0..<12 {
                offMap.append(try await client.metrics())
                try await Task.sleep(for: .milliseconds(500))
            }
            try encoder.encode(offMap).write(to: directory.appendingPathComponent("off-map-samples.json"), options: .atomic)
            note("Off-map route mask bytes: \(offMap.compactMap { $0.render.visibleRouteMaskBytes })")
            if let frame = try? await client.frame(after: 0, capturedAtOrAfter: offMap[0].timestampMs) {
                let decoded = try RendererBenchmarkFrameDecoder.decode(
                    frame.data, expectedPanelWidth: info.width, expectedPanelHeight: info.height,
                    rotationQuarters: info.viewRotation)
                try pngData(decoded)?.write(to: directory.appendingPathComponent("off-map.png"), options: .atomic)
            }
        } catch {
            try? await restore()
            throw error
        }
        try await restore()
        note("Saved device screen probe")
    }

    private static func recordFixedOrchard(
        client: SecureRendererBenchmarkHTTPClient,
        info: RendererBenchmarkDeviceInfo,
        map: RendererBenchmarkMapFixtureIdentity,
        route: RendererBenchmarkRouteFixtureIdentity,
        ble: BLEManager,
        directory: URL,
        note: (String) -> Void
    ) async throws {
        let profiles = ["design-night-reference", "design-night"]
        let encoder = JSONEncoder()
        var samples: [RendererBenchmarkMetricsSnapshot] = []
        var sequence: UInt32 = 0
        for pair in 0...10 {
            for profile in profiles {
                let window = try await client.beginWindow(
                    profileName: profile, runId: "orchard-fixed-camera",
                    repeatNumber: pair + 1, mapFixture: map, routeFixture: route)
                var accepted: RendererBenchmarkMetricsSnapshot?
                for _ in 0..<55 {
                    if let sample = try? await client.metrics(),
                       sample.window.id == window, sample.tuning.profile == profile,
                       sample.render.jobs.published == 1,
                       sample.render.timings.total.count == 1,
                       sample.render.buildings.extruded > 0,
                       (sample.render.visibleRouteMaskBytes ?? 0) > 0,
                       let camera = sample.camera, camera.enabled, !camera.hidden,
                       abs(Int(camera.displayedBearingTenths) + 2980) <= 8,
                       camera.markerAngleTenths == 0 {
                        accepted = sample
                        break
                    }
                    try await Task.sleep(for: .seconds(1))
                }
                guard let sample = accepted else {
                    throw SecureRendererBenchmarkControllerError.unavailable(
                        "No matched fixed-camera render for \(profile), pair \(pair).")
                }
                if pair > 0 {
                    samples.append(sample)
                    try encoder.encode(samples).write(
                        to: directory.appendingPathComponent("fixed-samples.json"), options: .atomic)
                }
                note("Fixed camera \(pair == 0 ? "warm-up" : "pair \(pair)") \(profile): \(sample.render.timings.total.lastMs) ms")
                if pair != 10 { continue }
                var wroteImage = false
                for _ in 0..<18 {
                    if let frame = try? await client.frame(after: sequence, capturedAtOrAfter: sample.timestampMs),
                       frame.camera?.frameSequence == sample.camera?.frameSequence {
                        let decoded = try RendererBenchmarkFrameDecoder.decode(
                            frame.data, expectedPanelWidth: info.width,
                            expectedPanelHeight: info.height, rotationQuarters: info.viewRotation)
                        sequence = decoded.sequence
                        if let png = pngData(decoded) {
                            try png.write(
                                to: directory.appendingPathComponent("\(profile).png"), options: .atomic)
                            wroteImage = true
                            break
                        }
                    }
                    try await Task.sleep(for: .milliseconds(500))
                }
                guard wroteImage else {
                    throw SecureRendererBenchmarkControllerError.unavailable(
                        "Could not capture the published \(profile) frame.")
                }
            }
        }
        let leave = await ble.activateDeviceScreen(.show([.navigation, .rideStats]))
        if case .replied(let reply) = leave,
           reply.activeScreenType == .navigation || reply.activeScreenType == .rideStats {
            for _ in 0..<15 {
                if let sample = try? await client.metrics(), sample.render.visibleRouteMaskBytes == 0 {
                    try encoder.encode(sample).write(
                        to: directory.appendingPathComponent("off-map.json"), options: .atomic)
                    note("Verified 0 published route mask bytes off the map")
                    break
                }
                try await Task.sleep(for: .milliseconds(400))
            }
            _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation]))
        }
        note("Saved fixed-camera metrics")
    }

    private static func recordMapDesignBLEReplay(
        coordinator: BikeComputerCoordinator,
        profile: String,
        directory: URL,
        note: (String) -> Void
    ) async throws {
        let ble = coordinator.bleManager
        let fixtureDigest = Data(SHA256.hash(data: Data("orchard-capture-route".utf8)))
        let nonce = UInt64.random(in: 1 ... UInt64.max)
        let replayProfile: UInt8? = profile == "design-night" ? 4 : (profile == "design-day" ? 5 : nil)
        guard ble.beginRendererBenchmarkWindow(
            profile: .current, repeatNumber: 1, runNonce: nonce,
            fixtureSHA256: fixtureDigest, fixtureID: "orchard-capture-route",
            replayProfile: replayProfile
        ) else {
            throw SecureRendererBenchmarkControllerError.unavailable("The BLE replay window could not start.")
        }
        try await Task.sleep(for: .seconds(2))
        coordinator.startForwardOrchardDemoRide()
        note("Recording the 24-second Orchard replay over Bluetooth")
        try await Task.sleep(for: .seconds(24))
        let prior = ble.rendererDiagnosticsRevision
        for tick in 0..<24 {
            if let json = ble.rendererDiagnosticsSnapshotJSON,
               ble.rendererDiagnosticsRevision != prior,
               let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
               let tuning = object["tuning"] as? [String: Any],
               tuning["profile"] as? String == profile,
               let identity = object["identity"] as? [String: Any],
               (identity["firmwareCommit"] as? String)?.hasPrefix("05c4a2ff") == true {
                try Data(json.utf8).write(to: directory.appendingPathComponent("ble-metrics.json"), options: .atomic)
                note("Saved BLE renderer metrics")
                return
            }
            if tick % 8 == 0 { _ = ble.requestRendererDiagnosticsSnapshot() }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw SecureRendererBenchmarkControllerError.invalidResponse("The device returned no matching BLE renderer metrics.")
    }

    private static func driveOrchardCameraTrial(
        _ trial: OrchardCameraTrial, coordinator: BikeComputerCoordinator,
        window: UInt32, zoom: UInt8, profile: String, routeHash: String,
        directory: URL, replacement: NavigationRouteV1? = nil, note: (String) -> Void
    ) async throws {
        var reroutedAt: Double?
        guard let fixture = coordinator.startOrchardCameraBenchmark(
            trial, replacement: replacement, onReroute: { reroutedAt = $0 }
        ) else {
            throw SecureRendererBenchmarkControllerError.unavailable("The saved Orchard turn could not be identified.")
        }
        var evidence: [String: Any] = [
            "window": window,
            "scenario": trial.rawValue,
            "zoom": zoom,
            "profile": profile,
            "start_m": fixture.startMeters,
            "turn_m": fixture.cornerMeters,
            "turn_ms_after_start": Int((fixture.cornerTime * 1000).rounded()),
            "approach_deg": fixture.entryHeading,
            "exit_deg": fixture.exitHeading,
            "route_sha256": routeHash
        ]
        if let oldExit = fixture.originalExitHeading {
            evidence["superseded_exit_deg"] = oldExit
        }
        if trial == .noisyWrongExit {
            evidence["wrong_exit_deg"] = fixture.wrongExitHeading
            evidence["heading_noise_deg"] = OrchardCameraFixture.wrongExitHeadingNoise
            evidence["cross_track_noise_m"] = OrchardCameraFixture.wrongExitCrossTrackNoise
        }
        note("Moving camera trial \(trial.rawValue), corner at \(fixture.cornerTime) s")
        try await Task.sleep(for: .seconds(32))
        guard coordinator.isNavigating else {
            throw SecureRendererBenchmarkControllerError.unavailable("The moving Orchard replay ended early.")
        }
        if trial == .reroute {
            guard let reroutedAt else {
                throw SecureRendererBenchmarkControllerError.unavailable("The alternate route was not applied during the replay.")
            }
            evidence["reroute_ms_after_start"] = Int((reroutedAt * 1000).rounded())
            evidence["replacement_point_count"] = replacement?.points.count
        }
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
            .write(to: directory.appendingPathComponent("trial.json"), options: .atomic)
        note("Moving camera trial complete")
    }

    private struct OrchardDeadlineFix: Codable {
        let scheduledMs: Int
        let offsetMeters: Double
        let speed: Double
        let exitCourse: Bool
    }

    private struct OrchardDeadlineTrace {
        let geometry: NavigationRouteV1
        let missed: Bool
        var confirmationMs = 5200

        private var approach: [OrchardDeadlineFix] {
            [
                .init(scheduledMs: 0, offsetMeters: -8.8, speed: 0, exitCourse: false),
                .init(scheduledMs: 1000, offsetMeters: -4.5, speed: 2.0, exitCourse: false),
                .init(scheduledMs: 2000, offsetMeters: -2.5, speed: 1.5, exitCourse: false),
                .init(scheduledMs: 3000, offsetMeters: -0.8, speed: 1.5, exitCourse: true)
            ] + stride(from: 4000, to: confirmationMs - 400, by: 1000).map {
                .init(scheduledMs: $0, offsetMeters: -0.7, speed: 1.5, exitCourse: true)
            }
        }

        var samples: [OrchardDeadlineFix] {
            if missed {
                return (0...20).map { tick in
                    .init(scheduledMs: tick * 1000, offsetMeters: -3.3 + Double(tick) * 1.5,
                          speed: 1.5, exitCourse: false)
                }
            }
            return approach + (0...17).map { tick in
                .init(scheduledMs: confirmationMs + tick * 1000, offsetMeters: 3 + Double(tick) * 2.2,
                      speed: 2.2, exitCourse: true)
            }
        }

        var confirmationSample: Int { missed ? -1 : approach.count }
        var scenario: String { missed ? "slow-miss" : "deadline-gap" }
        var entryBearing: Double { bearing(geometry.points[1], geometry.points[2]) }
        var exitBearing: Double { bearing(geometry.points[2], geometry.points[3]) }

        private func bearing(_ from: RouteCoordinateV1, _ to: RouteCoordinateV1) -> Double {
            let east = (to.longitude - from.longitude) * cos(from.latitude * .pi / 180)
            return (atan2(east, to.latitude - from.latitude) * 180 / .pi + 360)
                .truncatingRemainder(dividingBy: 360)
        }

        @MainActor
        func send(_ sample: OrchardDeadlineFix, using ble: BLEManager) throws {
            let corner = geometry.points[2]
            let onExit = !missed && sample.offsetMeters > 0
            let radians = (onExit ? exitBearing : entryBearing) * .pi / 180
            let degrees = sample.offsetMeters / 111_195
            guard ble.sendGPSPosition(
                lat: corner.latitude + degrees * cos(radians),
                lon: corner.longitude + degrees * sin(radians) / cos(corner.latitude * .pi / 180),
                heading: sample.exitCourse ? exitBearing : entryBearing,
                speedMetersPerSecond: sample.speed, horizontalAccuracyMeters: 3,
                locationTimestamp: Date()
            ) else {
                throw SecureRendererBenchmarkControllerError.unavailable("Could not send the Orchard test fix.")
            }
        }
    }

    private static func driveOrchardDeadlineTrial(
        _ trace: OrchardDeadlineTrace, ble: BLEManager, window: UInt32, zoom: UInt8,
        profile: String, directory: URL, note: (String) -> Void
    ) async throws {
        let samples = trace.samples
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let input = try encoder.encode(samples)
        try input.write(to: directory.appendingPathComponent("gps-trace.json"), options: .atomic)
        let sha = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        note("Moving deadline trial \(trace.scenario), SHA-256 \(sha)")
        let clock = ContinuousClock()
        let start = clock.now
        var sentMs: [Int] = []
        for sample in samples {
            try await clock.sleep(until: start.advanced(by: .milliseconds(sample.scheduledMs)))
            try trace.send(sample, using: ble)
            let elapsed = start.duration(to: clock.now).components
            sentMs.append(Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
        }
        let evidence: [String: Any] = [
            "window": window, "scenario": trace.scenario, "zoom": zoom, "profile": profile,
            "trace_sha256": sha, "entry_deg": trace.entryBearing, "exit_deg": trace.exitBearing,
            "sent_ms": sentMs, "corner_cross_sample": 3,
            "confirmation_sample": trace.confirmationSample
        ]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
            .write(to: directory.appendingPathComponent("trial.json"), options: .atomic)
        note("Moving deadline trial complete")
    }

    private struct OrchardForkFix: Codable {
        let scheduledMs: Int
        let distanceFromCornerMeters: Double
        let speedMetersPerSecond: Double
        var headingErrorDegrees: Double = 0
        var lateralErrorMeters: Double = 0
    }

    private static func driveOrchardSharperForkTrial(
        _ geometry: NavigationRouteV1, wrongExit: Bool, ble: BLEManager, window: UInt32, zoom: UInt8,
        profile: String, routeHash: String, directory: URL, note: (String) -> Void
    ) async throws {
        let corner = geometry.points[1]
        func bearing(_ from: RouteCoordinateV1, _ to: RouteCoordinateV1) -> Double {
            let east = (to.longitude - from.longitude) * cos(from.latitude * .pi / 180)
            return wrap(atan2(east, to.latitude - from.latitude) * 180 / .pi)
        }
        func wrap(_ heading: Double) -> Double {
            (heading + 360).truncatingRemainder(dividingBy: 360)
        }
        let approach = bearing(geometry.points[0], corner)
        let planned = bearing(corner, geometry.points[2])
        let direction = wrap(planned - approach + 180) >= 180 ? 1.0 : -1.0
        let ridden = wrongExit ? wrap(planned + 28 * direction) : planned
        let start = 15 - NavigationGeometryV1.cumulativeDistances(for: geometry.points)[1]
        let approachOffsets = (0...4).map { start + 25.0 / 3.6 * Double($0) }
            + [-10.1, -5.4, -5.4, -5.4, -5.4, -5.4, -4.4, -0.9]
        let approachSpeeds = Array(repeating: 25.0 / 3.6, count: 5)
            + [5.5, 0, 0, 0, 0, 0, 2.0, 3.8]
        var fixes = zip(approachOffsets, approachSpeeds).enumerated().map { tick, point in
            OrchardForkFix(scheduledMs: tick * 1000, distanceFromCornerMeters: point.0,
                           speedMetersPerSecond: point.1)
        }
        // Sample the near-corner error once before the paths separate. The first
        // wrong-branch fix combines a lagging course with lateral GPS drift.
        let headingErrors: [Double] = [-23, -8, 7, -7, 9, -5, 4, -3]
        let lateralErrors: [Double] = [1.45, 0.75, -1.4, 1.2, -0.9, 1.7, -1.6, 0.4]
        fixes += (0...18).map { tick in
            let noisy = wrongExit && tick < headingErrors.count
            return OrchardForkFix(scheduledMs: (13 + tick) * 1000,
                                  distanceFromCornerMeters: 3 + 4 * Double(tick),
                                  speedMetersPerSecond: 4,
                                  headingErrorDegrees: noisy ? headingErrors[tick] * direction : 0,
                                  lateralErrorMeters: noisy ? lateralErrors[tick] : 0)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let trace = try encoder.encode(fixes)
        try trace.write(to: directory.appendingPathComponent("gps-trace.json"), options: .atomic)
        let scenario = wrongExit ? "moving-sharper-wrong-fork" : "moving-sharper-fork-control"
        note("Moving camera trial \(scenario) with fixed BLE fixes")
        let clock = ContinuousClock()
        let started = clock.now
        var sent: [Int] = []
        for fix in fixes {
            try await clock.sleep(until: started.advanced(by: .milliseconds(fix.scheduledMs)))
            let branch = fix.distanceFromCornerMeters < 0 ? approach : ridden
            let tangent = branch * .pi / 180
            let lateral = tangent - direction * .pi / 2
            let north = fix.distanceFromCornerMeters * cos(tangent) + fix.lateralErrorMeters * cos(lateral)
            let east = fix.distanceFromCornerMeters * sin(tangent) + fix.lateralErrorMeters * sin(lateral)
            guard ble.sendGPSPosition(
                lat: corner.latitude + north / 111_195,
                lon: corner.longitude + east / (111_195 * cos(corner.latitude * .pi / 180)),
                heading: wrap(branch + fix.headingErrorDegrees), speedMetersPerSecond: fix.speedMetersPerSecond,
                horizontalAccuracyMeters: 5, locationTimestamp: Date()
            ) else {
                throw SecureRendererBenchmarkControllerError.unavailable("Could not send the Orchard fork fix.")
            }
            let elapsed = started.duration(to: clock.now).components
            sent.append(Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
        }
        let evidence: [String: Any] = [
            "window": window, "scenario": scenario, "zoom": zoom, "profile": profile,
            "route_sha256": routeHash, "approach_deg": approach, "exit_deg": planned,
            "ridden_exit_deg": ridden, "turn_ms_after_start": 13000, "sent_ms": sent,
            "trace_sha256": SHA256.hash(data: trace).map { String(format: "%02x", $0) }.joined()
        ]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
            .write(to: directory.appendingPathComponent("trial.json"), options: .atomic)
        note("Moving camera trial complete")
    }

    private static func recordOrchardCameraMatrix(
        coordinator: BikeComputerCoordinator, client: SecureRendererBenchmarkHTTPClient?,
        map: RendererBenchmarkMapFixtureIdentity, route: RendererBenchmarkRouteFixtureIdentity,
        zoom: UInt8, directory: URL, missedOnly: Bool = false,
        edgeRoutes: OrchardEdgeRoutes? = nil, deadlineFixtures: Bool = false,
        brakingAndLate: Bool = false, noisyWrongExit: Bool = false,
        sharperForkRoute: NavigationRouteV1? = nil, note: (String) -> Void
    ) async throws {
        let position = "design-night-predictive"
        let turns = "design-night-turns"
        let ble = coordinator.bleManager
        let routeDigest = Data(stride(from: 0, to: 64, by: 2).compactMap { offset in
            let start = route.sha256.index(route.sha256.startIndex, offsetBy: offset, limitedBy: route.sha256.endIndex)
            guard let start,
                  let end = route.sha256.index(start, offsetBy: 2, limitedBy: route.sha256.endIndex) else { return nil }
            return UInt8(route.sha256[start..<end], radix: 16)
        })
        guard routeDigest.count == 32 else {
            throw SecureRendererBenchmarkControllerError.invalidResponse("Invalid Orchard route digest.")
        }
        defer {
            if client == nil {
                _ = ble.beginRendererBenchmarkWindow(
                    profile: .current, repeatNumber: 1, runNonce: UInt64.random(in: 1 ... UInt64.max),
                    fixtureSHA256: routeDigest, fixtureID: route.id, replayProfile: 4)
            }
        }
        let missedCases: [(OrchardCameraTrial, String)] = [(.missed, position), (.missed, turns)]
        let cases: [(OrchardCameraTrial, String)] = (noisyWrongExit || sharperForkRoute != nil) ? [
            (.braking, turns), (.noisyWrongExit, turns)
        ] : brakingAndLate ? [
            (.braking, position), (.braking, turns), (.normal, position), (.normal, turns)
        ] : deadlineFixtures ? [
            (.normal, turns), (.missed, turns)
        ] : edgeRoutes != nil ? [
            (.sharp, position), (.sharp, turns), (.reroute, turns), (.reroute, position)
        ] : (missedOnly ? missedCases : [
            (.normal, position), (.normal, turns),
            (.braking, turns), (.braking, position)
        ] + missedCases)
        let batch = UUID().uuidString.lowercased()
        let timingOverride = directory.deletingLastPathComponent()
            .appendingPathComponent("orchard-deadline-confirmation-ms.txt")
        let confirmationMs = deadlineFixtures || brakingAndLate
            ? (try? String(contentsOf: timingOverride, encoding: .utf8))
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 5200
            : 5200
        guard !(deadlineFixtures || brakingAndLate) || (4500...6200).contains(confirmationMs) else {
            throw SecureRendererBenchmarkControllerError.invalidResponse("Invalid Orchard confirmation timing.")
        }
        for (index, item) in cases.enumerated() {
            let (trial, profile) = item
            let usesFixedDeadlineTrace = deadlineFixtures || (brakingAndLate && trial == .normal)
            let deadlineTrace = usesFixedDeadlineTrace ? edgeRoutes.map {
                OrchardDeadlineTrace(geometry: $0.replacement, missed: trial == .missed,
                                     confirmationMs: confirmationMs)
            } : nil
            if let deadlineTrace {
                try coordinator.startLocalMapDesignReplay(deadlineTrace.geometry)
            } else if let edgeRoutes {
                try coordinator.startLocalMapDesignReplay(trial == .sharp ? edgeRoutes.sharp : edgeRoutes.original)
            }
            guard coordinator.holdForwardOrchardDemoPose(atDistanceMeters: 15) != nil else {
                throw SecureRendererBenchmarkControllerError.unavailable("Could not reset the Orchard replay position.")
            }
            try await Task.sleep(for: .milliseconds(1200))
            let scenario = sharperForkRoute != nil
                ? (trial == .braking ? "moving-sharper-fork-control" : "moving-sharper-wrong-fork")
                : deadlineTrace?.scenario ?? trial.rawValue
            let output = directory.appendingPathComponent("\(scenario)-\(profile)", isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            note("Preparing trial \(index + 1)/\(cases.count) at zoom \(zoom): \(scenario) \(profile)")
            let gpsLease = deadlineTrace == nil ? nil : ble.beginDeviceGPSOverride()
            defer { if let gpsLease { ble.endDeviceGPSOverride(gpsLease) } }
            if let deadlineTrace {
                guard gpsLease != nil, let first = deadlineTrace.samples.first else {
                    throw SecureRendererBenchmarkControllerError.unavailable("The test GPS lease is unavailable.")
                }
                // Render the outgoing view first so its block is resident when
                // the trace starts. The host verifies residency in the new window.
                let exit = OrchardDeadlineTrace(geometry: deadlineTrace.geometry, missed: false)
                try exit.send(.init(scheduledMs: 0, offsetMeters: 9, speed: 0, exitCourse: true), using: ble)
                try await Task.sleep(for: .seconds(5))
                try deadlineTrace.send(
                    .init(scheduledMs: 0, offsetMeters: first.offsetMeters, speed: 0, exitCourse: false),
                    using: ble)
            }
            let window: UInt32
            let runID: String
            if let client {
                runID = "orchard-turn-matrix"
                window = try await client.beginWindow(
                    profileName: profile, runId: runID, repeatNumber: index + 1,
                    mapFixture: map, routeFixture: route)
                var settled = false
                for _ in 0..<30 {
                    if let metrics = try? await client.metrics(),
                       metrics.window.id == window, metrics.tuning.profile == profile,
                       metrics.render.jobs.published > 0, metrics.render.buildings.extruded > 0 {
                        settled = true
                        break
                    }
                    try await Task.sleep(for: .seconds(1))
                }
                guard settled else {
                    throw SecureRendererBenchmarkControllerError.unavailable("The Orchard camera trial did not settle before moving.")
                }
            } else {
                let nonce = UInt64.random(in: 1 ... UInt64.max)
                runID = String(format: "ble-%016llx", nonce)
                let arm: [String: Any] = [
                    "batch": batch, "nonce": runID, "repeat": index + 1,
                    "profile": profile, "zoom": zoom, "scenario": scenario
                ]
                try JSONSerialization.data(withJSONObject: arm, options: .sortedKeys)
                    .write(to: directory.appendingPathComponent("arm.json"), options: .atomic)
                guard ble.beginRendererBenchmarkWindow(
                    profile: .current, repeatNumber: UInt16(index + 1), runNonce: nonce,
                    fixtureSHA256: routeDigest, fixtureID: route.id,
                    replayProfile: profile == turns ? 8 : 7
                ) else {
                    throw SecureRendererBenchmarkControllerError.unavailable("Could not submit the Orchard Bluetooth window.")
                }
                window = try await waitForOrchardSerialAcknowledgement(
                    runID: runID, directory: directory)
            }
            if let sharperForkRoute {
                // The ordinary stationary heartbeat keeps the map presentable
                // while the host waits for the rendered zoom acknowledgement.
                guard let forkLease = ble.beginDeviceGPSOverride() else {
                    throw SecureRendererBenchmarkControllerError.unavailable("The Orchard fork GPS lease is unavailable.")
                }
                defer { ble.endDeviceGPSOverride(forkLease) }
                try await driveOrchardSharperForkTrial(
                    sharperForkRoute, wrongExit: trial != .braking, ble: ble, window: window, zoom: zoom,
                    profile: profile, routeHash: route.sha256, directory: output, note: note)
            } else if let deadlineTrace {
                try await driveOrchardDeadlineTrial(deadlineTrace, ble: ble, window: window, zoom: zoom,
                                                    profile: profile, directory: output, note: note)
            } else {
                try await driveOrchardCameraTrial(
                    trial, coordinator: coordinator, window: window, zoom: zoom, profile: profile,
                    routeHash: route.sha256, directory: output,
                    replacement: trial == .reroute ? edgeRoutes?.replacement : nil, note: note)
            }
            if let client {
                let metrics = try await client.metrics()
                guard metrics.window.id == window, metrics.tuning.profile == profile else {
                    throw SecureRendererBenchmarkControllerError.invalidResponse("The renderer window changed during the Orchard trial.")
                }
                try JSONEncoder().encode(metrics).write(
                    to: output.appendingPathComponent("metrics.json"), options: .atomic)
                note("Saved renderer metrics for trial \(index + 1)/\(cases.count)")
            }
        }
        note("Orchard camera matrix complete")
    }

    private static func waitForOrchardSerialAcknowledgement(
        runID: String, directory: URL
    ) async throws -> UInt32 {
        let url = directory.appendingPathComponent("ack-\(runID).txt")
        for _ in 0..<60 {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               let window = UInt32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               window & 0x8000_0000 != 0 {
                try FileManager.default.removeItem(at: url)
                return window
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw SecureRendererBenchmarkControllerError.unavailable("No rendered Bluetooth window was confirmed on USB serial.")
    }

    private static func recordSingaporeRide(
        coordinator: BikeComputerCoordinator,
        client: SecureRendererBenchmarkHTTPClient,
        info: RendererBenchmarkDeviceInfo,
        directory: URL,
        captureFloorMs: UInt32,
        captureDurationMs: UInt32,
        note: (String) -> Void
    ) async throws {
        var newerThan: UInt32 = 0
        var startTime: UInt32?
        var frames = 0
        var failures = 0
        let deadline = ProcessInfo.processInfo.systemUptime + Double(captureDurationMs) / 1000 + 35
        let indexURL = directory.appendingPathComponent("ride-frames.tsv")
        var index = ""
        while coordinator.isNavigating, ProcessInfo.processInfo.systemUptime < deadline, frames < 200 {
            let response: (data: Data, camera: RendererCameraEvidence?)?
            do {
                response = try await client.frame(
                    after: newerThan, capturedAtOrAfter: captureFloorMs, timeoutInterval: 5)
            } catch {
                failures += 1
                try await Task.sleep(for: .milliseconds(180))
                continue
            }
            guard let response else {
                try await Task.sleep(for: .milliseconds(180))
                continue
            }
            let decoded = try RendererBenchmarkFrameDecoder.decode(
                response.data, expectedPanelWidth: info.width,
                expectedPanelHeight: info.height, rotationQuarters: info.viewRotation)
            newerThan = decoded.sequence
            guard let png = pngData(decoded) else { continue }
            if startTime == nil {
                startTime = decoded.capturedAtMs
                coordinator.startForwardOrchardDemoRide()
                note("Recording Orchard replay frames")
            }
            guard let startTime else { continue }
            let elapsed = decoded.capturedAtMs &- startTime
            let name = String(format: "ride-%03d.png", frames)
            try png.write(to: directory.appendingPathComponent(name), options: .atomic)
            index += "\(elapsed)\t\(decoded.sequence)\t\(name)\n"
            try Data(index.utf8).write(to: indexURL, options: .atomic)
            frames += 1
            if frames % 15 == 0 {
                note("Ride capture: \(frames) frames at \(elapsed / 1000) seconds")
            }
            if elapsed >= captureDurationMs {
                note("Ride frames complete: \(frames) frames over \(elapsed) ms; request retries \(failures)")
                return
            }
        }
        throw SecureRendererBenchmarkControllerError.unavailable(
            "The ride capture ended after \(frames) frames; request retries \(failures).")
    }

    static func captureSingaporeFriends(coordinator: BikeComputerCoordinator) async {
        let ble = coordinator.bleManager
        let transfer = DeviceTransferManager()
        let directory = URL.documentsDirectory.appendingPathComponent("Singapore175FriendsDemo", isDirectory: true)
        let progressURL = directory.appendingPathComponent("progress.txt")
        var progress = ""
        func note(_ text: String) {
            progress += text + "\n"
            try? Data(progress.utf8).write(to: progressURL, options: .atomic)
        }
        var opened = false
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            note("Capturing Orchard friends on the standalone map")
            let session = try await transfer.enterRemoteDebug(bleManager: ble) { note($0) }
            opened = true
            guard let client = SecureRendererBenchmarkHTTPClient(deviceSession: session) else {
                throw SecureRendererBenchmarkControllerError.unavailable("Could not open secure capture.")
            }
            defer { client.invalidate() }
            let info = try await client.info()
            guard info.target == "WAVESHARE_AMOLED_175", info.width == 466, info.height == 466 else {
                throw SecureRendererBenchmarkControllerError.invalidResponse("Unexpected display.")
            }
            try await client.wakeForScreenshot()
            var sequence: UInt32 = 0
            for index in 1...5 {
                try await Task.sleep(for: .seconds(2))
                guard let frame = try await client.frame(after: sequence, capturedAtOrAfter: 0) else { continue }
                let decoded = try RendererBenchmarkFrameDecoder.decode(
                    frame.data, expectedPanelWidth: info.width,
                    expectedPanelHeight: info.height, rotationQuarters: info.viewRotation)
                sequence = decoded.sequence
                guard let png = pngData(decoded) else { continue }
                try png.write(to: directory.appendingPathComponent("friends-\(index).png"), options: .atomic)
                note("Saved friends frame \(index)")
            }
        } catch {
            note("Friends capture error: \(error.localizedDescription)")
        }
        if opened {
            do {
                try await transfer.exitRemoteDebug(bleManager: ble)
                note("Friends device debug ended")
            } catch {
                note("Friends debug cleanup: \(error.localizedDescription)")
            }
        }
    }

    static func singaporeBuildingCount(
        session: DeviceTransferSession,
        activateHighDensityFor map: RendererBenchmarkMapFixtureIdentity? = nil
    ) async throws -> RendererBenchmarkMetricsSnapshot {
        guard let client = SecureRendererBenchmarkHTTPClient(deviceSession: session) else {
            throw SecureRendererBenchmarkControllerError.unavailable("The secure console is unavailable.")
        }
        defer { client.invalidate() }

        let requestID: UInt32?
        if let map {
            requestID = try await client.beginWindow(
                profile: .high,
                runId: "singapore-orchard-demo",
                repeatNumber: 1,
                mapFixture: map,
                routeFixture: RendererBenchmarkRouteFixtureIdentity(
                    id: "orchard-capture-route",
                    sha256: "c00181ac143b736bc43f304ec08f7e90a2f7da6aed76a1a77f2c8d3d87b44f81",
                    mode: "ordinary-ble-1hz"
                )
            )
        } else {
            requestID = nil
        }

        for _ in 0..<(requestID == nil ? 1 : 6) {
            let metrics = try await client.metrics()
            if metrics.render.timings.total.count > 0,
               requestID.map({ metrics.window.id == $0 }) ?? true {
                return metrics
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw SecureRendererBenchmarkControllerError.invalidResponse("Waiting for a completed map render.")
    }

    @Published private(set) var terminalOutcome: RendererBenchmarkTerminalOutcome?
    @Published private(set) var canRetryEvidenceExport = false
    private var requestedStopReason: RendererBenchmarkStopReason?
    private var didFinishMeasurements = false
    private var activeGates: RendererBenchmarkGates?
    private var pendingExport: (entries: [(String, Data)], passed: Bool,
                                forbiddenValues: [String])?
    @Published private(set) var isRunning = false
    @Published private(set) var status = "Idle"
    @Published private(set) var completedRunCount = 0
    @Published private(set) var totalRunCount =
        SecureRendererBenchmarkPlan.totalComparisonRunCount + 1
    @Published private(set) var errorMessage: String?
    @Published private(set) var exportURL: URL?
    @Published private(set) var automatedPassed: Bool?

    private weak var replay: RendererBenchmarkReplayCoordinator?
    private weak var bleManager: BLEManager?
    private var task: Task<Void, Never>?
    private var stopRequested = false
    private var client: SecureRendererBenchmarkHTTPClient?
    private var lastFrameSequence: UInt32 = 0
    private var screenshotEntries: [(String, Data)] = []
    private var previousIdleTimerDisabled: Bool?
    private var profileMayNeedRestoration = false
    private var expectedSession: DeviceTransferSession?
    private var lastMeasuredSnapshot: RendererBenchmarkMetricsSnapshot?
    private var partialSamples: [RendererBenchmarkEvidenceSample] = []
    private var startupTrace = RendererBenchmarkStartupTrace()
    private var collectingStartupEvidence = false
    private let windowAdmission = RendererBenchmarkWindowAdmission()

    var progressDescription: String {
        guard isRunning else { return status }
        return "\(status) (\(completedRunCount)/\(totalRunCount))"
    }

    func start(
        bleManager: BLEManager,
        replay: RendererBenchmarkReplayCoordinator,
        isNavigationActive: Bool,
        bundle: Bundle = .main
    ) {
        guard !isRunning else { return }
        let deviceSession = RemoteDeviceDebugSessionPolicy.activeSession(
            bleManager: bleManager
        )
        let map = bleManager.activeDeviceMap
        let readiness = SecureRendererBenchmarkReadiness.blocker(
            for: SecureRendererBenchmarkReadinessInputs(
                isConnected: bleManager.isConnected,
                isNavigationReady: bleManager.isNavigationReady,
                supportsRendererDiagnostics:
                    bleManager.supportsRendererDiagnostics,
                supportsRendererBenchmarkSample:
                    bleManager.supportsRendererBenchmarkSample,
                isNavigationActive: isNavigationActive,
                hasSecureSession: deviceSession != nil,
                hasActiveMap: map != nil,
                hasManifestReceipt: map?.manifestReceipt != nil,
                hasMapBounds: map?.bounds != nil,
                storageBackend: bleManager.deviceStorageBackend,
                storagePowerCycleRequired:
                    bleManager.deviceStoragePowerCycleRequired,
                manualReplayIsRunning: replay.isRunning
            )
        )
        if let readiness {
            failStart(readiness.message)
            return
        }
        guard let deviceSession,
              let map,
              let mapReceipt = map.manifestReceipt,
              let mapBounds = map.bounds else {
            failStart(
                "The secure sweep readiness changed before it could start. Refresh and try again."
            )
            return
        }
        guard let client = SecureRendererBenchmarkHTTPClient(
            deviceSession: deviceSession
        ) else {
            failStart("The in-memory pinned HTTPS session is unavailable.")
            return
        }
        let mapFixture = RendererBenchmarkMapFixtureIdentity(
            id: map.mapID,
            sha256: mapReceipt
        )
        terminalOutcome = nil
        requestedStopReason = nil
        didFinishMeasurements = false
        activeGates = nil
        pendingExport = nil
        canRetryEvidenceExport = false
        self.client = client
        expectedSession = deviceSession
        lastMeasuredSnapshot = nil
        partialSamples = []
        startupTrace = RendererBenchmarkStartupTrace()
        startupTrace.recordNetworkTransport(deviceSession.networkTransport)
        collectingStartupEvidence = true
        self.replay = replay
        self.bleManager = bleManager
        stopRequested = false
        completedRunCount = 0
        totalRunCount = SecureRendererBenchmarkPlan.totalComparisonRunCount + 1
        screenshotEntries.removeAll(keepingCapacity: true)
        lastFrameSequence = 0
        errorMessage = nil
        exportURL = nil
        automatedPassed = nil
        profileMayNeedRestoration = false
        previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        isRunning = true
        status = "Loading pinned inputs"
        task = Task { @MainActor [weak self] in
            await self?.run(
                deviceSession: deviceSession,
                mapFixture: mapFixture,
                mapBounds: mapBounds,
                bundle: bundle
            )
        }
    }

    func stop(clearRoute: Bool = true,
              reason: RendererBenchmarkStopReason = .user) {
        guard isRunning else { return }
        captureStartupEvidence(phase: "stop_requested_" + reason.rawValue)
        // Cleanup still runs. Do not relabel already completed measurements,
        // or replace the first interruption with a later cascading event.
        if !didFinishMeasurements {
            if requestedStopReason == nil { requestedStopReason = reason }
            stopRequested = true
        }
        // Stop GPS immediately; HTTPS cleanup may take several seconds.
        replay?.stop(clearRoute: clearRoute, restoreCurrent: false)
        status = "Stopping and restoring Current"
    }

    private func failStart(_ message: String) {
        errorMessage = message
        status = "Unavailable"
        automatedPassed = nil
    }

    private func run(
        deviceSession: DeviceTransferSession,
        mapFixture: RendererBenchmarkMapFixtureIdentity,
        mapBounds: OfflineMapPreviewBounds,
        bundle: Bundle
    ) async {
        guard let client, let replay, let bleManager else {
            finishFailure("The benchmark controller lost its runtime state.")
            return
        }
        var cleanupRestoredCurrent = false
        var cleanupRouteFixture: RendererBenchmarkRouteFixtureIdentity?
        var runs: [RendererBenchmarkRunEvidence] = []
        var completedSoakRun: RendererBenchmarkRunEvidence?
        let forbiddenValues = [
            deviceSession.sessionToken ?? "",
            deviceSession.baseURL.absoluteString,
            deviceSession.tlsCertificateSHA256,
            deviceSession.accessPointPassphrase ?? "",
        ]
        do {
            let routeLoaded = try RendererBenchmarkFixture.load(bundle: bundle)
            let gatesLoaded = try RendererBenchmarkGates.load(bundle: bundle)
            activeGates = gatesLoaded.gates
            let routeHash = Self.sha256Hex(routeLoaded.sha256)
            guard routeLoaded.fixture.id == "shanghai-jingan-renderer-v1",
                  routeLoaded.fixture.cadenceHz == 1,
                  routeLoaded.fixture.points.count == 120,
                  routeHash ==
                    "0fec6228e89cdb6841b971226c5fdedcc5e711dcb9b0e72bcaf95da4f6452f64"
            else {
                throw SecureRendererBenchmarkControllerError.unavailable(
                    "The checked-in Shanghai renderer fixture identity changed."
                )
            }
            guard let routeCoverage = RendererBenchmarkRouteCoverage(
                fixture: routeLoaded.fixture,
                mapBounds: mapBounds
            ) else {
                throw SecureRendererBenchmarkControllerError.unavailable(
                    "The checked-in Shanghai renderer fixture has invalid bounds."
                )
            }
            guard routeCoverage.coversEntireRoute else {
                throw SecureRendererBenchmarkControllerError.unavailable(
                    routeCoverage.failureDescription(mapBounds: mapBounds)
                )
            }
            let routeFixture = RendererBenchmarkRouteFixtureIdentity(
                id: routeLoaded.fixture.id,
                sha256: routeHash,
                mode: SecureRendererBenchmarkPlan.routeMode
            )
            cleanupRouteFixture = routeFixture
            let gatesSHA256 = Self.sha256Hex(
                Data(SHA256.hash(data: gatesLoaded.data))
            )
            guard let currentAppIdentity = MapStreamAppBuildIdentity.current else {
                throw SecureRendererBenchmarkControllerError.unavailable(
                    "Install a clean, exact-head Debug app build before collecting acceptance evidence."
                )
            }
            let appIdentity = RendererBenchmarkAppBuildIdentity(
                schemaVersion: currentAppIdentity.schemaVersion,
                build: currentAppIdentity.build,
                gitSha: currentAppIdentity.gitSha,
                componentSha256: currentAppIdentity.componentSha256
            )

            try checkSecureSessionContinuity()
            status = "Settling authenticated BLE setup"
            guard await bleManager.waitForNavigationWritesToDrain(
                timeoutSeconds: 15
            ) else {
                throw SecureRendererBenchmarkControllerError.unavailable(
                    "Authenticated BLE setup traffic did not settle before the benchmark."
                )
            }
            try checkSecureSessionContinuity()
            status = "Validating exact device identity"
            let info = try await client.info()
            let initialMetrics = try await metricsWithRetry(
                client: client,
                enforceContinuity: false
            )
            try checkSecureSessionContinuity()
            let baseline = try validatePreflight(
                info: info,
                metrics: initialMetrics,
                storageBackend: bleManager.deviceStorageBackend,
                storagePowerCycleRequired:
                    bleManager.deviceStoragePowerCycleRequired
            )
            guard baseline.board == "WAVESHARE_AMOLED_175" ||
                    baseline.board == "WAVESHARE_AMOLED_206" else {
                throw SecureRendererBenchmarkControllerError.invalidResponse(
                    "The renderer benchmark target is unsupported."
                )
            }

            // Prove the HTTP window and fixtures before emitting any GPS/marker.
            let rootRunID = Self.makeRootRunID()
            let setupRunID = "\(rootRunID)-setup"
            status = "Opening and verifying measurement window"
            let setupWindowID = try await beginTrackedWindow(
                client: client, profile: .current, runId: setupRunID,
                repeatNumber: 1, mapFixture: mapFixture,
                routeFixture: routeFixture
            )
            let setupSnapshot = try await waitForWindow(
                client: client, windowID: setupWindowID, runID: setupRunID,
                repeatNumber: 1, profile: .current, timeoutSeconds: 10,
                enforceContinuity: false
            )
            try checkSecureSessionContinuity()
            let setupFailures = RendererBenchmarkEvaluator.identityFailures(
                snapshot: setupSnapshot, baseline: baseline, profile: .current,
                runId: setupRunID, repeatNumber: 1, mapFixture: mapFixture,
                routeFixture: routeFixture, windowId: setupWindowID
            )
            guard setupFailures.isEmpty else {
                throw SecureRendererBenchmarkControllerError.invalidResponse(
                    setupFailures.joined(separator: ", ")
                )
            }
            lastMeasuredSnapshot = setupSnapshot
            status = "Starting pinned 1 Hz replay"
            replay.start(
                bleManager: bleManager,
                isNavigationActive: false,
                bundle: bundle
            )
            guard replay.isRunning else {
                throw SecureRendererBenchmarkControllerError.unavailable(
                    replay.errorMessage ?? "The pinned 1 Hz replay could not start."
                )
            }
            try checkContinuity()

            for item in SecureRendererBenchmarkPlan.comparisonRuns() {
                try checkContinuity()
                let index = runs.count + 1
                status = "Run \(index)/\(SecureRendererBenchmarkPlan.totalComparisonRunCount): \(item.profile.title)"
                let evidence = try await executeRun(
                    client: client,
                    baseline: baseline,
                    profile: item.profile,
                    repeatNumber: item.repeatNumber,
                    durationSeconds: gatesLoaded.gates.comparisonDurationSeconds,
                    soak: false,
                    rootRunID: rootRunID,
                    mapFixture: mapFixture,
                    routeFixture: routeFixture,
                    expectedRouteSampleCount: routeLoaded.fixture.points.count,
                    gates: gatesLoaded.gates
                )
                runs.append(evidence)
                partialSamples = []
                completedRunCount = runs.count
            }
            RendererBenchmarkEvaluator.applyCrossRunMemoryGates(
                runs: &runs,
                gates: gatesLoaded.gates
            )
            let aggregate = RendererBenchmarkEvaluator.aggregate(runs: runs)
            let selection = RendererBenchmarkEvaluator.selectCandidate(
                aggregate: aggregate,
                gates: gatesLoaded.gates
            )
            var soakRun: RendererBenchmarkRunEvidence?
            if let selectedName = selection.selected,
               let selected = RendererBenchmarkProfile(wireName: selectedName) {
                status = "300-second soak: \(selected.title)"
                soakRun = try await executeRun(
                    client: client,
                    baseline: baseline,
                    profile: selected,
                    repeatNumber:
                        SecureRendererBenchmarkPlan.comparisonRepeats + 1,
                    durationSeconds:
                        SecureRendererBenchmarkPlan.soakDurationSeconds,
                    soak: true,
                    rootRunID: rootRunID,
                    mapFixture: mapFixture,
                    routeFixture: routeFixture,
                    expectedRouteSampleCount: routeLoaded.fixture.points.count,
                    gates: gatesLoaded.gates
                )
                completedSoakRun = soakRun
                completedRunCount = totalRunCount
            }

            didFinishMeasurements = true
            status = "Restoring Current profile"
            cleanupRestoredCurrent = await restoreCurrentProfile(
                client: client,
                rootRunID: rootRunID,
                mapFixture: mapFixture,
                routeFixture: routeFixture
            )
            replay.stop(clearRoute: true, restoreCurrent: false)
            let outcome = makeTerminalOutcome(
                execution: .completed, cleanupRestoredCurrent: cleanupRestoredCurrent,
                runs: runs, soakRun: soakRun, reason: nil
            )
            terminalOutcome = outcome
            let passed = outcome.automatedPassed
            let report = SecureRendererBenchmarkEvidenceReport(
                schema: 1,
                source: "bicino-debug-secure-sweep-v1",
                generatedAt: ISO8601DateFormatter().string(from: Date()),
                appIdentity: appIdentity,
                identity: baseline,
                mapFixture: mapFixture,
                routeFixture: routeFixture,
                gatesSHA256: gatesSHA256,
                gates: gatesLoaded.gates,
                schedule: SecureRendererBenchmarkPlan.balancedSchedule().map {
                    $0.map(\.wireName)
                },
                runs: runs,
                aggregate: aggregate,
                selection: selection,
                soakRun: soakRun,
                cleanupRestoredCurrent: cleanupRestoredCurrent,
                automatedPassed: passed,
                remainingPhysicalGates: [
                    "AMOLED motion, tearing, color, and brightness",
                    "daylight usefulness versus 3D clutter",
                    "physical capacitive touch",
                    "natural Core Location and BLE jitter ride",
                    "battery and thermal impact",
                    "full-power-cycle SDMMC and repeated iPhone authentication",
                    "Waveshare board-family physical acceptance",
                ]
            )
            automatedPassed = passed
            status = outcome.status
            errorMessage = passed ? nil : outcome.details
            do {
                exportURL = try exportEvidence(
                    report: report, forbiddenValues: forbiddenValues
                )
            } catch {
                // Export I/O cannot retroactively turn a completed sweep into
                // a transport abort or discard its full comparison/soak report.
                status = outcome.status + " — evidence export failed"
                errorMessage = outcome.details + "\nEvidence ZIP could not be written."
            }
        } catch {
            let execution = termination(for: error)
            captureStartupEvidence(phase: "failure_before_cleanup")
            if profileMayNeedRestoration {
                status = "Restoring Current profile"
                cleanupRestoredCurrent = await restoreCurrentProfile(
                    client: client,
                    rootRunID: Self.makeRootRunID(),
                    mapFixture: mapFixture,
                    routeFixture: cleanupRouteFixture
                )
            }
            replay.stop(clearRoute: true, restoreCurrent: false)
            automatedPassed = false
            let message: String
            switch execution {
            case .userCancelled: message = "Cancelled by the user."
            case .lifecycleCancelled: message = "Cancelled by a lifecycle change."
            case .transportAborted where requestedStopReason == .transport:
                message = "The authenticated BLE/debug transport ended."
            default:
                message = (error as? LocalizedError)?.errorDescription ??
                    "The secure renderer benchmark failed."
            }
            errorMessage = profileMayNeedRestoration ?
                message + " Current-profile cleanup was not confirmed." : message
            let outcome = makeTerminalOutcome(
                execution: execution, cleanupRestoredCurrent: cleanupRestoredCurrent,
                runs: runs, soakRun: completedSoakRun, reason: message
            )
            terminalOutcome = outcome
            status = outcome.status
            errorMessage = outcome.details
            do {
                let interrupted = RendererBenchmarkInterruptedEvidence(
                    schema: 1, source: "bicino-debug-secure-sweep-interrupted-v1",
                    automatedPassed: false,
                    stopped: execution == .userCancelled || execution == .lifecycleCancelled,
                    reason: errorMessage ?? message,
                    cleanupRestoredCurrent: cleanupRestoredCurrent,
                    completedRuns: runs, partialSamples: partialSamples,
                    lastSnapshot: lastMeasuredSnapshot
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                exportURL = try exportArchive(
                    entries: screenshotEntries + [
                        ("renderer-benchmark-interrupted.json",
                         try encoder.encode(interrupted)),
                    ],
                    automatedPassed: false, forbiddenValues: forbiddenValues
                )
                status += " — partial evidence available"
            } catch {
                errorMessage = (errorMessage ?? message) +
                    " Partial evidence could not be exported safely."
            }
        }
        client.invalidate()
        self.client = nil
        expectedSession = nil
        self.bleManager = nil
        self.replay = nil
        restoreIdleTimer()
        task = nil
        isRunning = false
        stopRequested = false
        profileMayNeedRestoration = false
    }

    private func validatePreflight(
        info: RendererBenchmarkDeviceInfo,
        metrics: RendererBenchmarkMetricsSnapshot,
        storageBackend: String?,
        storagePowerCycleRequired: Bool?
    ) throws -> RendererBenchmarkEvidenceIdentity {
        let expectedGeometry: [String: (Int, Int, Int)] = [
            "WAVESHARE_AMOLED_175": (466, 466, 1),
            "WAVESHARE_AMOLED_206": (410, 502, 0),
        ]
        guard let geometry = expectedGeometry[info.target],
              info.ok,
              info.schema == 1,
              info.session.active,
              info.session.mode == "debug",
              info.width == geometry.0,
              info.height == geometry.1,
              info.viewRotation == geometry.2,
              info.pixelFormat == "rgb565le",
              info.deviceId.utf8.count == 16,
              Self.isLowercaseHex(info.deviceId, count: 16),
              info.firmware.target == info.target,
              Self.isLowercaseHex(info.firmware.gitSha, count: 40),
              !info.firmware.version.isEmpty,
              info.buildProfile == "\(info.target)_REMOTE_DEBUG",
              metrics.ok,
              metrics.schema == 1,
              metrics.identity.deviceId == info.deviceId,
              metrics.identity.firmwareCommit == info.firmware.gitSha,
              metrics.identity.board == info.target,
              metrics.identity.buildProfile == info.buildProfile,
              storageBackend == "sdmmc",
              storagePowerCycleRequired == false,
              metrics.remoteDebug.active else {
            throw SecureRendererBenchmarkControllerError.invalidResponse(
                "The secure endpoint did not prove an exact remote-debug build and boot identity."
            )
        }
        return RendererBenchmarkEvidenceIdentity(
            deviceId: info.deviceId,
            firmwareCommit: info.firmware.gitSha,
            firmwareVersion: info.firmware.version,
            firmwareBuild: info.firmware.build,
            board: info.target,
            buildProfile: info.buildProfile,
            storageBackend: storageBackend ?? "",
            storagePowerCycleRequired: storagePowerCycleRequired ?? true,
            bootId: metrics.identity.bootId,
            resetReason: metrics.identity.resetReason
        )
    }

    private func executeRun(
        client: SecureRendererBenchmarkHTTPClient,
        baseline: RendererBenchmarkEvidenceIdentity,
        profile: RendererBenchmarkProfile,
        repeatNumber: Int,
        durationSeconds: Int,
        soak: Bool,
        rootRunID: String,
        mapFixture: RendererBenchmarkMapFixtureIdentity,
        routeFixture: RendererBenchmarkRouteFixtureIdentity,
        expectedRouteSampleCount: Int,
        gates: RendererBenchmarkGates
    ) async throws -> RendererBenchmarkRunEvidence {
        let runKind = soak ? "s" : "r"
        let runID = "\(rootRunID)-\(runKind)-\(profile.wireName.first!)-\(repeatNumber)"
        try await warmUp(
            client: client,
            profile: profile,
            repeatNumber: repeatNumber,
            runID: "\(rootRunID)-w-\(profile.wireName.first!)-\(repeatNumber)",
            mapFixture: mapFixture,
            routeFixture: routeFixture,
            gates: gates
        )
        let windowID = try await beginTrackedWindow(
            client: client,
            profile: profile,
            runId: runID,
            repeatNumber: repeatNumber,
            mapFixture: mapFixture,
            routeFixture: routeFixture
        )
        let initialSnapshot = try await waitForWindow(
            client: client,
            windowID: windowID,
            runID: runID,
            repeatNumber: repeatNumber,
            profile: profile,
            timeoutSeconds: 10
        )
        let checkpoints = SecureRendererBenchmarkPlan.checkpointIndexes(
            sampleCount: expectedRouteSampleCount,
            fractions: gates.checkpointFractions
        )
        var pending = Set(checkpoints)
        var screenshots: [RendererBenchmarkScreenshotEvidence] = []
        var snapshots: [RendererBenchmarkMetricsSnapshot] = []
        var samples: [RendererBenchmarkEvidenceSample] = []
        partialSamples = []
        var failures: [String] = []
        var previousSequence: UInt32? = initialSnapshot.sequence
        var previousTimestamp: UInt32? = initialSnapshot.timestampMs
        let started = Date()
        func record(
            _ snapshot: RendererBenchmarkMetricsSnapshot,
            captureCheckpoints: Bool = true
        ) async throws {
            let identityFailures = RendererBenchmarkEvaluator.identityFailures(
                snapshot: snapshot,
                baseline: baseline,
                profile: profile,
                runId: runID,
                repeatNumber: repeatNumber,
                mapFixture: mapFixture,
                routeFixture: routeFixture,
                windowId: windowID
            )
            guard identityFailures.isEmpty else {
                throw SecureRendererBenchmarkControllerError.invalidResponse(
                    identityFailures.joined(separator: ", ")
                )
            }
            if let previousSequence {
                let delta = snapshot.sequence &- previousSequence
                guard delta != 0, delta < 0x8000_0000 else {
                    throw SecureRendererBenchmarkControllerError.invalidResponse(
                        "Renderer metrics sequence regressed or repeated."
                    )
                }
            }
            if let previousTimestamp {
                let delta = snapshot.timestampMs &- previousTimestamp
                guard delta != 0, delta < 0x8000_0000 else {
                    throw SecureRendererBenchmarkControllerError.invalidResponse(
                        "Device uptime regressed or repeated during the sweep."
                    )
                }
            }
            previousSequence = snapshot.sequence
            previousTimestamp = snapshot.timestampMs
            let elapsed = Date().timeIntervalSince(started)
            snapshots.append(snapshot)
            samples.append(RendererBenchmarkEvaluator.sample(
                snapshot: snapshot,
                elapsedSeconds: elapsed,
                bleTransport:
                    self.bleManager?.rendererBenchmarkBLETransportEvidence(),
                replayTiming:
                    self.replay?.rendererBenchmarkReplayTimingEvidence()
            ))
            lastMeasuredSnapshot = snapshot
            partialSamples = samples
            if captureCheckpoints,
               snapshot.routeReplay.valid,
               snapshot.routeReplay.fixtureMatches,
               snapshot.routeReplay.sampleCount == expectedRouteSampleCount {
                for checkpoint in pending.sorted() where
                    SecureRendererBenchmarkPlan.circularSampleDistance(
                        snapshot.routeReplay.sampleIndex,
                        checkpoint,
                        count: expectedRouteSampleCount
                    ) <= gates.checkpointToleranceSamples {
                    do {
                        screenshots.append(try await captureScreenshot(
                            client: client,
                            profile: profile,
                            repeatNumber: repeatNumber,
                            checkpoint: checkpoint,
                            routeReplay: snapshot.routeReplay,
                            baseline: baseline,
                            gates: gates
                        ))
                    } catch {
                        failures.append(
                            (error as? LocalizedError)?.errorDescription ??
                                "checkpoint_screenshot_failed"
                        )
                    }
                    pending.remove(checkpoint)
                }
            }
        }
        while Date().timeIntervalSince(started) < Double(durationSeconds) {
            try checkContinuity()
            try await record(try await metricsWithRetry(client: client))
            let remaining = Double(durationSeconds) -
                Date().timeIntervalSince(started)
            if remaining > 0 {
                try await pause(
                    seconds: min(gates.pollIntervalSeconds, remaining)
                )
            }
        }
        // A blocking checkpoint-frame response can cross the window deadline.
        // Always collect one terminal snapshot so cadence, job, memory, and
        // crypto counters include the complete measurement interval.
        try checkContinuity()
        let pendingBeforeTerminalSnapshot = pending.count
        try await record(try await metricsWithRetry(client: client))
        if pending.count < pendingBeforeTerminalSnapshot {
            // A terminal checkpoint frame extends the window. Capture final
            // cadence, memory, job, and crypto counters after that response.
            try checkContinuity()
            try await record(
                try await metricsWithRetry(client: client),
                captureCheckpoints: false
            )
        }
        guard let summary = RendererBenchmarkEvaluator.summary(
            snapshots: snapshots,
            samples: samples
        ), let finalSnapshot = snapshots.last else {
            throw SecureRendererBenchmarkControllerError.invalidResponse(
                "The benchmark window produced no renderer metrics."
            )
        }
        failures += RendererBenchmarkEvaluator.evaluate(
            snapshots: snapshots,
            samples: samples,
            summary: summary,
            durationSeconds: durationSeconds,
            screenshotCount: screenshots.count,
            checkpointCount: checkpoints.count,
            expectedRouteSampleCount: expectedRouteSampleCount,
            gates: gates
        )
        let postInfo = try await client.info()
        if postInfo.deviceId != baseline.deviceId ||
            postInfo.firmware.gitSha != baseline.firmwareCommit ||
            postInfo.buildProfile != baseline.buildProfile {
            failures.append("device_reset_or_replaced")
        }
        failures = Array(Set(failures)).sorted()
        return RendererBenchmarkRunEvidence(
            schema: 1,
            runId: runID,
            windowId: windowID,
            profile: profile.wireName,
            repeatNumber: repeatNumber,
            durationSeconds: durationSeconds,
            soak: soak,
            passed: failures.isEmpty,
            failures: failures,
            summary: summary,
            samples: samples,
            screenshots: screenshots,
            finalSnapshot: finalSnapshot
        )
    }

    private func warmUp(
        client: SecureRendererBenchmarkHTTPClient,
        profile: RendererBenchmarkProfile,
        repeatNumber: Int,
        runID: String,
        mapFixture: RendererBenchmarkMapFixtureIdentity,
        routeFixture: RendererBenchmarkRouteFixtureIdentity,
        gates: RendererBenchmarkGates
    ) async throws {
        collectingStartupEvidence = true
        captureStartupEvidence(phase: "opening_\(profile.wireName)_warmup")
        let windowID = try await beginTrackedWindow(
            client: client,
            profile: profile,
            runId: runID,
            repeatNumber: repeatNumber,
            mapFixture: mapFixture,
            routeFixture: routeFixture
        )
        var warmupSnapshot = try await waitForWindow(
            client: client,
            windowID: windowID,
            runID: runID,
            repeatNumber: repeatNumber,
            profile: profile,
            timeoutSeconds: 10
        )
        captureStartupEvidence(phase: "warmup_opened", snapshot: warmupSnapshot,
                               preserveWarmupBoundary: true)
        let markerDeadline = Date().addingTimeInterval(12)
        status = "Warm-up: waiting for 1 Hz marker (\(profile.title))"
        var markerConfirmed = false
        while Date() < markerDeadline {
            try checkContinuity()
            let snapshot = try await metricsWithRetry(client: client)
            warmupSnapshot = snapshot
            if snapshot.routeReplay.valid && snapshot.routeReplay.fixtureMatches {
                markerConfirmed = true
                break
            }
            try await pause(seconds: 0.5)
        }
        guard markerConfirmed else {
            throw SecureRendererBenchmarkControllerError.unavailable(
                "The device did not confirm the in-app 1 Hz route marker."
            )
        }
        status = "Warming up \(profile.title)"
        let warmDeadline = Date().addingTimeInterval(
            Double(gates.warmupSeconds)
        )
        while Date() < warmDeadline {
            try checkContinuity()
            warmupSnapshot = try await metricsWithRetry(client: client)
            try await pause(seconds: min(
                gates.pollIntervalSeconds,
                max(warmDeadline.timeIntervalSinceNow, 0)
            ))
        }
        captureStartupEvidence(phase: "warmup_completed", snapshot: warmupSnapshot,
                               preserveWarmupBoundary: true)
        collectingStartupEvidence = false
        status = "Measuring \(profile.title), repeat \(repeatNumber)"
    }

    private func waitForWindow(
        client: SecureRendererBenchmarkHTTPClient,
        windowID: UInt32,
        runID: String,
        repeatNumber: Int,
        profile: RendererBenchmarkProfile,
        timeoutSeconds: TimeInterval,
        enforceContinuity: Bool = true
    ) async throws -> RendererBenchmarkMetricsSnapshot {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var lastError: Error?
        while Date() < deadline {
            if enforceContinuity { try checkContinuity() }
            do {
                let snapshot = try await metricsWithRetry(
                    client: client,
                    timeoutSeconds: min(
                        2,
                        max(deadline.timeIntervalSinceNow, 0.1)
                    ),
                    enforceContinuity: enforceContinuity
                )
                if snapshot.window.id == windowID,
                   snapshot.window.runId == runID,
                   snapshot.window.repeatNumber == repeatNumber,
                   snapshot.tuning.profile == profile.wireName {
                    return snapshot
                }
            } catch {
                lastError = error
            }
            if Date() < deadline { try await pause(seconds: 0.35) }
        }
        if let lastError {
            throw lastError
        }
        throw SecureRendererBenchmarkControllerError.invalidResponse(
            "The device did not apply the requested renderer window."
        )
    }

    private func metricsWithRetry(
        client: SecureRendererBenchmarkHTTPClient,
        timeoutSeconds: TimeInterval =
            SecureRendererBenchmarkHTTPPolicy.metricsRecoveryTimeout,
        enforceContinuity: Bool = true
    ) async throws -> RendererBenchmarkMetricsSnapshot {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var lastError: Error?
        repeat {
            if enforceContinuity { try checkContinuity() }
            if collectingStartupEvidence {
                captureStartupEvidence(phase: "before_metrics")
            }
            do {
                let snapshot = try await client.metrics(
                    timeoutInterval: min(
                        SecureRendererBenchmarkHTTPPolicy.controlRequestTimeout,
                        max(deadline.timeIntervalSinceNow, 0.1)
                    )
                )
                if enforceContinuity { lastMeasuredSnapshot = snapshot }
                if collectingStartupEvidence {
                    captureStartupEvidence(phase: "metrics_received", snapshot: snapshot)
                }
                return snapshot
            } catch {
                lastError = error
                if Date() < deadline { try await pause(seconds: 0.3) }
            }
        } while Date() < deadline
        throw lastError ?? SecureRendererBenchmarkControllerError.invalidResponse(
            "Renderer metrics became unavailable."
        )
    }

    private func captureScreenshot(
        client: SecureRendererBenchmarkHTTPClient,
        profile: RendererBenchmarkProfile,
        repeatNumber: Int,
        checkpoint: Int,
        routeReplay: RendererBenchmarkMetricsSnapshot.RouteReplay,
        baseline: RendererBenchmarkEvidenceIdentity,
        gates: RendererBenchmarkGates
    ) async throws -> RendererBenchmarkScreenshotEvidence {
        let geometry = baseline.board == "WAVESHARE_AMOLED_175"
            ? (width: 466, height: 466, rotation: 1)
            : (width: 410, height: 502, rotation: 0)
        // A stale buffered frame is rejected cheaply by the firmware with
        // HTTP 204 before it captures the marker-bound successor. Leave room
        // for one bounded physical-tail frame attempt and a fresh pinned-
        // session retry if the persistent connection has to be discarded.
        let deadline = Date().addingTimeInterval(
            SecureRendererBenchmarkHTTPPolicy.screenshotRecoveryTimeout
        )
        var lastError: Error?
        while Date() < deadline {
            try checkContinuity()
            do {
                guard let frame = try await client.frame(
                    after: lastFrameSequence,
                    capturedAtOrAfter: routeReplay.receivedAtMs,
                    timeoutInterval: min(
                        SecureRendererBenchmarkHTTPPolicy.frameRequestTimeout,
                        max(deadline.timeIntervalSinceNow, 0.1)
                    )
                ) else {
                    try await pause(seconds: 0.25)
                    continue
                }
                let decoded = try RendererBenchmarkFrameDecoder.decode(
                    frame.data,
                    expectedPanelWidth: geometry.width,
                    expectedPanelHeight: geometry.height,
                    rotationQuarters: geometry.rotation
                )
                lastFrameSequence = decoded.sequence
                switch RendererBenchmarkCheckpointFramePolicy.decision(
                    capturedAtMs: decoded.capturedAtMs,
                    markerReceivedAtMs: routeReplay.receivedAtMs,
                    maximumAgeMs: gates.absolute.maximumRouteMarkerAgeMs
                ) {
                case .beforeMarker:
                    continue
                case .tooLate:
                    throw SecureRendererBenchmarkControllerError.invalidResponse(
                        "A checkpoint frame missed its route-marker window."
                    )
                case .accept(let lag):
                    guard let png = Self.pngData(decoded) else {
                        throw SecureRendererBenchmarkControllerError.invalidResponse(
                            "A checkpoint frame could not be encoded as PNG."
                        )
                    }
                    let path = String(format:
                        "screenshots/%@-repeat-%02d-checkpoint-%03d-sample-%03d.png",
                        profile.wireName,
                        repeatNumber,
                        checkpoint,
                        routeReplay.sampleIndex
                    )
                    screenshotEntries.append((path, png))
                    return RendererBenchmarkScreenshotEvidence(
                        checkpointSampleIndex: checkpoint,
                        observedSampleIndex: routeReplay.sampleIndex,
                        frameSequence: decoded.sequence,
                        capturedAtMs: decoded.capturedAtMs,
                        markerReceivedAtMs: routeReplay.receivedAtMs,
                        captureLagMs: lag,
                        path: path,
                        bytes: png.count,
                        sha256: Self.sha256Hex(Data(SHA256.hash(data: png))),
                        camera: frame.camera
                    )
                }
            } catch {
                lastError = error
                try await pause(seconds: 0.25)
            }
        }
        throw lastError ?? SecureRendererBenchmarkControllerError.invalidResponse(
            "A checkpoint frame was unavailable."
        )
    }

    private func restoreCurrentProfile(
        client: SecureRendererBenchmarkHTTPClient,
        rootRunID: String,
        mapFixture: RendererBenchmarkMapFixtureIdentity,
        routeFixture: RendererBenchmarkRouteFixtureIdentity?
    ) async -> Bool {
        guard let routeFixture else { return false }
        let deadline = Date().addingTimeInterval(
            SecureRendererBenchmarkHTTPPolicy.cleanupRecoveryTimeout
        )
        while Date() < deadline {
            do {
                let runID = "\(rootRunID)-cleanup"
                let windowID = try await beginPacedWindow(
                    client: client,
                    profile: .current,
                    runId: runID,
                    repeatNumber: 1,
                    mapFixture: mapFixture,
                    routeFixture: routeFixture,
                    enforceContinuity: false
                )
                _ = try await waitForWindow(
                    client: client,
                    windowID: windowID,
                    runID: runID,
                    repeatNumber: 1,
                    profile: .current,
                    timeoutSeconds: 1.5,
                    enforceContinuity: false
                )
                profileMayNeedRestoration = false
                return true
            } catch {
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        return false
    }

    private func beginTrackedWindow(
        client: SecureRendererBenchmarkHTTPClient,
        profile: RendererBenchmarkProfile,
        runId: String,
        repeatNumber: Int,
        mapFixture: RendererBenchmarkMapFixtureIdentity,
        routeFixture: RendererBenchmarkRouteFixtureIdentity
    ) async throws -> UInt32 {
        let restorationWasAlreadyNeeded = profileMayNeedRestoration
        do {
            let requestID = try await beginPacedWindow(
                client: client,
                profile: profile,
                runId: runId,
                repeatNumber: repeatNumber,
                mapFixture: mapFixture,
                routeFixture: routeFixture
            )
            profileMayNeedRestoration = true
            return requestID
        } catch let error as SecureRendererBenchmarkControllerError {
            if case .httpStatus = error {
                profileMayNeedRestoration = restorationWasAlreadyNeeded
            } else {
                profileMayNeedRestoration = true
            }
            throw error
        } catch {
            profileMayNeedRestoration = true
            throw error
        }
    }

    private func beginPacedWindow(
        client: SecureRendererBenchmarkHTTPClient,
        profile: RendererBenchmarkProfile,
        runId: String,
        repeatNumber: Int,
        mapFixture: RendererBenchmarkMapFixtureIdentity,
        routeFixture: RendererBenchmarkRouteFixtureIdentity,
        enforceContinuity: Bool = true
    ) async throws -> UInt32 {
        try await windowAdmission.execute(
            check: {
                // Setup precedes replay. Cleanup intentionally runs after Stop,
                // but still uses the same pinned client and bounded pacing.
                if enforceContinuity { try self.checkSecureSessionContinuity() }
            },
            isRateLimited: { error in
                guard let error = error as? SecureRendererBenchmarkControllerError,
                      case .httpStatus(let status, let code) = error else {
                    return false
                }
                return RendererBenchmarkWindowAdmission.isRetryable(
                    status: status, code: code
                )
            },
            operation: {
                try await client.beginWindow(
                    profile: profile, runId: runId, repeatNumber: repeatNumber,
                    mapFixture: mapFixture, routeFixture: routeFixture
                )
            }
        )
    }

    private func checkContinuity() throws {
        try checkSecureSessionContinuity()
        guard let replay, replay.isRunning else {
            throw SecureRendererBenchmarkControllerError.transportEnded(
                "The authenticated renderer replay ended."
            )
        }
    }

    private func checkSecureSessionContinuity() throws {
        guard !stopRequested else {
            throw SecureRendererBenchmarkControllerError.stopped
        }
        guard let bleManager,
              bleManager.isConnected,
              bleManager.isNavigationReady,
              bleManager.supportsRendererDiagnostics,
              bleManager.supportsRendererBenchmarkSample,
              bleManager.deviceStorageBackend == "sdmmc",
              bleManager.deviceStoragePowerCycleRequired == false,
              let expectedSession,
              RemoteDeviceDebugSessionPolicy.hasSameAuthorizationIdentity(
                RemoteDeviceDebugSessionPolicy.activeSession(bleManager: bleManager),
                as: expectedSession
              ) else {
            throw SecureRendererBenchmarkControllerError.transportEnded(
                "The authenticated secure debug session ended."
            )
        }
    }

    private func pause(seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(
            nanoseconds: UInt64(min(seconds, 60) * 1_000_000_000)
        )
    }

    private func exportEvidence(
        report: SecureRendererBenchmarkEvidenceReport,
        forbiddenValues: [String]
    ) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let reportData = try encoder.encode(report)
        guard RendererBenchmarkEvidenceSecurityPolicy.isSecretFree(
            jsonData: reportData
        ) else {
            throw SecureRendererBenchmarkProtocolError.invalidEvidence
        }
        var entries = screenshotEntries
        entries.append(("renderer-benchmark.json", reportData))
        entries.append(("renderer-benchmark.csv", Self.csvData(report)))
        entries.append(("renderer-benchmark.md", Self.markdownData(report)))
        return try exportArchive(
            entries: entries, automatedPassed: report.automatedPassed,
            forbiddenValues: forbiddenValues
        )
    }

    private func exportArchive(
        entries initialEntries: [(String, Data)],
        automatedPassed: Bool,
        forbiddenValues: [String]
    ) throws -> URL {
        var entries = initialEntries
        let traceEncoder = JSONEncoder()
        traceEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let terminalOutcome {
            entries.append(("renderer-benchmark-outcome.json",
                            try traceEncoder.encode(terminalOutcome)))
        }
        entries.append((
            "renderer-benchmark-startup.json",
            try traceEncoder.encode(startupTrace)
        ))
        for (path, data) in entries where path.hasSuffix(".json") {
            guard RendererBenchmarkEvidenceSecurityPolicy.isSecretFree(
                jsonData: data
            ) else { throw SecureRendererBenchmarkProtocolError.invalidEvidence }
        }
        entries.sort { $0.0 < $1.0 }
        try Self.validateTextEvidence(entries, forbiddenValues: forbiddenValues)

        let files = entries.map { path, data in
            [
                "path": path,
                "bytes": data.count,
                "sha256": Self.sha256Hex(Data(SHA256.hash(data: data))),
            ] as [String: Any]
        }
        let manifestObject: [String: Any] = [
            "schema": 1,
            "kind": "bicino-renderer-benchmark-evidence",
            "automatedPassed": automatedPassed,
            "files": files,
        ]
        let manifest = try JSONSerialization.data(
            withJSONObject: manifestObject,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) + Data("\n".utf8)
        guard RendererBenchmarkEvidenceSecurityPolicy.isSecretFree(
            jsonData: manifest
        ) else {
            throw SecureRendererBenchmarkProtocolError.invalidEvidence
        }
        entries.append(("manifest.json", manifest))
        let checksumText = entries.sorted { $0.0 < $1.0 }.map { path, data in
            "\(Self.sha256Hex(Data(SHA256.hash(data: data))))  \(path)"
        }.joined(separator: "\n") + "\n"
        entries.append(("checksums.sha256", Data(checksumText.utf8)))
        try Self.validateTextEvidence(entries, forbiddenValues: forbiddenValues)
        entries.sort { $0.0 < $1.0 }

        let nonce = UUID().uuidString.prefix(8).lowercased()
        let filename =
            "Bicino-Renderer-Benchmark-\(Int(Date().timeIntervalSince1970))-\(nonce).zip"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            filename,
            isDirectory: false
        )
        // Only retain a retry after all secret checks have succeeded. The
        // retry uses the same checks and never depends on a live BLE session.
        pendingExport = (initialEntries, automatedPassed, forbiddenValues)
        do {
            try RideDiagnosticsStoredZipWriter.write(entries: entries, to: url)
            pendingExport = nil
            canRetryEvidenceExport = false
            return url
        } catch {
            canRetryEvidenceExport = true
            throw error
        }
    }

    func retryEvidenceExport() {
        guard !isRunning, let pendingExport else { return }
        do {
            exportURL = try exportArchive(
                entries: pendingExport.entries, automatedPassed: pendingExport.passed,
                forbiddenValues: pendingExport.forbiddenValues
            )
            if let terminalOutcome {
                status = terminalOutcome.status
                errorMessage = terminalOutcome.automatedPassed ? nil : terminalOutcome.details
            }
        } catch {
            status = (terminalOutcome?.status ?? "Evidence retained") + " — evidence export failed"
            errorMessage = (terminalOutcome?.details ?? "") + "\nEvidence ZIP could not be written."
        }
    }

    private func termination(for error: Error) -> RendererBenchmarkExecutionOutcome {
        if didFinishMeasurements { return .completed }
        if let requestedStopReason { return requestedStopReason.executionOutcome }
        if error is CancellationError { return .lifecycleCancelled }
        if let failure = error as? SecureRendererBenchmarkControllerError {
            switch failure {
            case .network(_, _, _), .httpStatus(_, _), .transportEnded(_):
                return .transportAborted
            default: break
            }
        }
        return .executionAborted
    }

    private func makeTerminalOutcome(
        execution: RendererBenchmarkExecutionOutcome,
        cleanupRestoredCurrent: Bool,
        runs: [RendererBenchmarkRunEvidence],
        soakRun: RendererBenchmarkRunEvidence?, reason: String?
    ) -> RendererBenchmarkTerminalOutcome {
        let allRuns = runs + (soakRun.map { [$0] } ?? [])
        let failures = allRuns.flatMap { run in
            run.failures.map { raw -> RendererBenchmarkGateFailure in
                let gate = raw.split(separator: ":", maxSplits: 1).first.map(String.init) ?? raw
                var observed: UInt64?
                var limit: UInt64?
                if gate == "gps_packet_gap" {
                    observed = UInt64(run.summary.maximumGpsPacketGapMs)
                    limit = activeGates.map { UInt64($0.absolute.maximumGpsPacketGapMs) }
                } else if gate == "stale_route_marker" {
                    // Maximum observed/sample age, not a continuous peak.
                    observed = run.samples.compactMap { sample in
                        RendererBenchmarkObservation.markerAgeMs(
                            timestampMs: sample.timestampMs,
                            receivedAtMs: sample.routeReplay.receivedAtMs,
                            valid: sample.routeReplay.valid && sample.routeReplay.fixtureMatches
                        )
                    }.max()
                    limit = activeGates.map { UInt64($0.absolute.maximumRouteMarkerAgeMs) }
                }
                return RendererBenchmarkGateFailure(
                    runId: run.runId, profile: run.profile, repeatNumber: run.repeatNumber,
                    soak: run.soak, rawFailure: raw, observed: observed,
                    limit: limit, unit: observed == nil ? nil : "ms"
                )
            }
        }
        let cleanup: RendererBenchmarkCleanupOutcome = cleanupRestoredCurrent ?
            .restoredCurrent : (profileMayNeedRestoration ? .failed : .notRequired)
        return RendererBenchmarkTerminalOutcome(
            schema: 1, execution: execution, cleanup: cleanup,
            expectedComparisons: SecureRendererBenchmarkPlan.totalComparisonRunCount,
            completedComparisons: runs.count, passedComparisons: runs.filter(\.passed).count,
            soakCompleted: soakRun != nil, soakPassed: soakRun?.passed == true,
            failures: failures, interruptionReason: reason
        )
    }

    private func captureStartupEvidence(
        phase: String,
        snapshot: RendererBenchmarkMetricsSnapshot? = nil,
        preserveWarmupBoundary: Bool = false
    ) {
        guard let bleManager, let replay else { return }
        let sample = RendererBenchmarkStartupSample(
            phase: phase,
            bleTransport: bleManager.rendererBenchmarkBLETransportEvidence(),
            replayTiming: replay.rendererBenchmarkReplayTimingEvidence(),
            window: snapshot?.window,
            routeReplay: snapshot?.routeReplay,
            replayTransport: snapshot?.replayTransport,
            renderCount: snapshot?.render.jobs.completed,
            psramFree: snapshot?.memory.psram.free,
            psramLargest: snapshot?.memory.psram.largestBlock,
            deliveryTiming: snapshot?.deliveryTiming
        )
        startupTrace.record(sample)
        if preserveWarmupBoundary { startupTrace.recordWarmupBoundary(sample) }
    }

    private static func validateTextEvidence(
        _ entries: [(String, Data)],
        forbiddenValues: [String]
    ) throws {
        let forbidden = forbiddenValues.filter { !$0.isEmpty }.map { Data($0.utf8) }
        for (path, data) in entries where
            path.hasSuffix(".json") || path.hasSuffix(".csv") ||
                path.hasSuffix(".md") || path.hasSuffix(".sha256") {
            if forbidden.contains(where: { data.range(of: $0) != nil }) {
                throw SecureRendererBenchmarkProtocolError.invalidEvidence
            }
        }
    }

    private static func csvData(
        _ report: SecureRendererBenchmarkEvidenceReport
    ) -> Data {
        let header = [
            "runId", "profile", "repeat", "durationSeconds", "soak", "passed",
            "failures", "renderP95Ms", "uiMaximumGapMs", "flushP95Ms",
            "minimumInternalFree", "minimumInternalLargest", "minimumPsramFree",
            "minimumPsramLargest", "minimumDmaFree", "minimumDmaLargest",
            "cryptoHeadroomRejections", "cryptoOperationFailures",
        ]
        let rows = report.runs + (report.soakRun.map { [$0] } ?? [])
        let lines = [header] + rows.map { run in
            let summary = run.summary
            return [
                run.runId, run.profile, String(run.repeatNumber),
                String(run.durationSeconds), String(run.soak), String(run.passed),
                run.failures.joined(separator: ";"), String(summary.renderP95Ms),
                String(summary.uiMaximumGapMs), String(summary.flushP95Ms),
                String(summary.minimumInternalFree),
                String(summary.minimumInternalLargest),
                String(summary.minimumPsramFree), String(summary.minimumPsramLargest),
                String(summary.minimumDmaFree), String(summary.minimumDmaLargest),
                String(summary.cryptoHeadroomRejections),
                String(summary.cryptoOperationFailures),
            ]
        }
        return Data((lines.map { row in
            row.map(Self.csvField).joined(separator: ",")
        }.joined(separator: "\n") + "\n").utf8)
    }

    private static func csvField(_ value: String) -> String {
        guard value.contains(",") || value.contains("\"") ||
                value.contains("\n") else { return value }
        return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private static func markdownData(
        _ report: SecureRendererBenchmarkEvidenceReport
    ) -> Data {
        var lines = [
            "# Secure renderer benchmark",
            "",
            "- Automated gates: \(report.automatedPassed ? "passed" : "failed")",
            "- iOS commit/component: `\(report.appIdentity.gitSha)` / `\(report.appIdentity.componentSha256)`",
            "- Firmware commit: `\(report.identity.firmwareCommit)`",
            "- Target/profile: `\(report.identity.board)` / `\(report.identity.buildProfile)`",
            "- Storage: `\(report.identity.storageBackend)` / power-cycle required: \(report.identity.storagePowerCycleRequired)",
            "- Map: `\(report.mapFixture.id)` (`\(report.mapFixture.sha256)`)",
            "- Route: `\(report.routeFixture.id)` (`\(report.routeFixture.sha256)`)",
            "- Selected soak profile: `\(report.selection.selected ?? "none")`",
            "- Current profile restored: \(report.cleanupRestoredCurrent ? "yes" : "no")",
            "",
            "| Profile | Repeat | Kind | Result | Render p95 | DMA minimum | Crypto rejects | Crypto failures |",
            "|---|---:|---|---|---:|---:|---:|---:|",
        ]
        for run in report.runs + (report.soakRun.map { [$0] } ?? []) {
            lines.append(
                "| \(run.profile) | \(run.repeatNumber) | \(run.soak ? "soak" : "comparison") | \(run.passed ? "pass" : "fail") | \(run.summary.renderP95Ms) | \(run.summary.minimumDmaFree) | \(run.summary.cryptoHeadroomRejections) | \(run.summary.cryptoOperationFailures) |"
            )
        }
        lines += ["", "Physical acceptance remains required.", ""]
        return Data(lines.joined(separator: "\n").utf8)
    }

    private static func pngData(
        _ frame: RendererBenchmarkDecodedFrame
    ) -> Data? {
        guard let provider = CGDataProvider(data: frame.rgba as CFData),
              let image = CGImage(
                width: frame.width,
                height: frame.height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: frame.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.last.rawValue
                ),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else { return nil }
        return UIImage(cgImage: image).pngData()
    }

    private static func makeRootRunID() -> String {
        let epoch = String(UInt64(Date().timeIntervalSince1970), radix: 16)
        let nonce = UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
            .prefix(6)
        return "rb-\(epoch)-\(nonce)"
    }

    private static func isLowercaseHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func finishFailure(_ message: String) {
        client?.invalidate()
        client = nil
        restoreIdleTimer()
        task = nil
        errorMessage = message
        automatedPassed = false
        status = "Failed"
        isRunning = false
    }

    private func restoreIdleTimer() {
        guard let previousIdleTimerDisabled else { return }
        UIApplication.shared.isIdleTimerDisabled = previousIdleTimerDisabled
        self.previousIdleTimerDisabled = nil
    }
}
#endif
