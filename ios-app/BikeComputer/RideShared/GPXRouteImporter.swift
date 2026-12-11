import Foundation

enum GPXRouteImporterError: Error, Equatable, LocalizedError {
    case fileTooLarge
    case malformedXML
    case invalidCoordinate
    case tooManyPoints
    case noUsableRoute
    case invalidRoute

    var errorDescription: String? {
        switch self {
        case .fileTooLarge: String(localized: "The GPX file exceeds the 4 MiB route limit.")
        case .malformedXML: String(localized: "The GPX file is malformed.")
        case .invalidCoordinate: String(localized: "The GPX file contains an invalid coordinate.")
        case .tooManyPoints: String(localized: "The GPX route contains too many points.")
        case .noUsableRoute: String(localized: "The GPX file has no usable route or track segment.")
        case .invalidRoute: String(localized: "The GPX geometry cannot be used by Bicino.")
        }
    }
}

enum GPXRouteImportSourceV1: Equatable {
    case local(createdAt: Date)
    case strava(receipt: StravaRouteImportReceiptV1)

    var provider: RouteProviderMetadataV1 {
        switch self {
        case .local: RouteProviderPolicyV1.importedGPX
        case .strava: RouteProviderPolicyV1.strava
        }
    }

    var sourceReference: RouteSourceReferenceV1? {
        switch self {
        case .local: nil
        case .strava(let receipt): receipt.routeURL.sourceReference
        }
    }

    var createdAt: Date {
        switch self {
        case .local(let createdAt): createdAt
        case .strava(let receipt): receipt.fetchedAt
        }
    }

    var deleteAfter: Date? {
        switch self {
        case .local: nil
        case .strava(let receipt): receipt.deleteAfter
        }
    }

    var startFallback: String {
        switch self {
        case .local: "GPX start"
        case .strava: "Strava start"
        }
    }

    var destinationFallback: String {
        switch self {
        case .local: "GPX destination"
        case .strava: "Strava destination"
        }
    }

    var followInstruction: String {
        switch self {
        case .local: "Follow imported GPX route"
        case .strava: "Follow Strava route"
        }
    }
}

/// An imported route plus its per-vertex `<ele>` values, aligned with
/// `archive.route.points`. Elevations stay outside the route contract so the
/// archive hash and older iPhone/Watch decoders are unchanged.
struct GPXRouteImportV1: Equatable {
    let archive: NavigationRouteArchiveV1
    /// `nil` when the file has no `<ele>` at all. Values are raw metres as
    /// written; trust is decided separately before they become a profile.
    let vertexElevations: [Double?]?
}

enum GPXRouteImporterV1 {
    nonisolated static let maximumInputBytes = 4 * 1_024 * 1_024

    static func archive(
        data: Data,
        fallbackName: String,
        routeID: UUID = UUID(),
        createdAt: Date = Date(),
        localeIdentifier: String = RouteInstructionLanguage.localeIdentifier
    ) throws -> NavigationRouteArchiveV1 {
        try importRoute(
            data: data,
            fallbackName: fallbackName,
            routeID: routeID,
            revision: 1,
            source: .local(createdAt: createdAt),
            localeIdentifier: localeIdentifier
        ).archive
    }

    static func archive(
        data: Data,
        fallbackName: String,
        routeID: UUID,
        revision: UInt32,
        source importSource: GPXRouteImportSourceV1,
        localeIdentifier: String = RouteInstructionLanguage.localeIdentifier
    ) throws -> NavigationRouteArchiveV1 {
        try importRoute(
            data: data,
            fallbackName: fallbackName,
            routeID: routeID,
            revision: revision,
            source: importSource,
            localeIdentifier: localeIdentifier
        ).archive
    }

    static func importRoute(
        data: Data,
        fallbackName: String,
        routeID: UUID = UUID(),
        revision: UInt32 = 1,
        source importSource: GPXRouteImportSourceV1,
        localeIdentifier: String = RouteInstructionLanguage.localeIdentifier
    ) throws -> GPXRouteImportV1 {
        guard !data.isEmpty, data.count <= maximumInputBytes else {
            throw GPXRouteImporterError.fileTooLarge
        }
        let collector = GPXCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else {
            throw collector.failure ?? .malformedXML
        }
        if let failure = collector.failure { throw failure }

        let routeCandidates = collector.routeSelections.map {
            GPXSelection(points: deduplicated($0.points), name: $0.name)
        }
        let trackCandidates = collector.trackSelections.map {
            GPXSelection(points: deduplicated($0.points), name: $0.name)
        }
        let selected: GPXSelection
        if let route = routeCandidates.max(by: {
            $0.points.count < $1.points.count
        }), route.points.count >= 2 {
            selected = route
        } else if let track = trackCandidates.max(by: {
            $0.points.count < $1.points.count
        }), track.points.count >= 2 {
            selected = track
        } else {
            throw GPXRouteImporterError.noUsableRoute
        }

        let pointsWithNames = try pointsForDevice(selected.points)
        let points = pointsWithNames.map(\.coordinate)
        let elevations = pointsWithNames.map(\.elevation)
        guard points.count <= NavigationRouteLimitsV1.production.maximumPoints
        else { throw GPXRouteImporterError.tooManyPoints }
        guard let bounds = RouteBoundsV1.enclosing(points) else {
            throw GPXRouteImporterError.noUsableRoute
        }
        let cumulative = NavigationGeometryV1.cumulativeDistances(for: points)
        guard let distance = cumulative.last, distance > 0 else {
            throw GPXRouteImporterError.noUsableRoute
        }

        let importedName = normalizedLabel(
            selected.name,
            fallback: normalizedFallbackName(fallbackName)
        )
        let destinationName = normalizedLabel(
            pointsWithNames.last?.name,
            fallback: importSource.destinationFallback
        )
        let route = NavigationRouteV1(
            id: routeID,
            revision: revision,
            provider: importSource.provider,
            sourceReference: importSource.sourceReference,
            localeIdentifier: localeIdentifier,
            transportType: .cycling,
            source: RouteEndpointV1(
                coordinate: points[0],
                label: normalizedLabel(
                    pointsWithNames.first?.name,
                    fallback: importSource.startFallback
                )
            ),
            destination: RouteEndpointV1(
                coordinate: points[points.count - 1],
                label: destinationName
            ),
            bounds: bounds,
            distanceMeters: distance,
            expectedTravelTimeSeconds: nil,
            name: importedName,
            points: points,
            steps: steps(
                points: pointsWithNames,
                cumulativeDistances: cumulative,
                destinationName: destinationName,
                followInstruction: importSource.followInstruction
            ),
            normalizationVersion: 1
        )
        do {
            let archive = try NavigationRouteArchiveV1.create(
                route: route,
                createdAt: importSource.createdAt,
                deleteAfter: importSource.deleteAfter,
                purpose: .offlineNavigation
            )
            return GPXRouteImportV1(
                archive: archive,
                vertexElevations: elevations.contains { $0 != nil } ? elevations : nil
            )
        } catch {
            throw GPXRouteImporterError.invalidRoute
        }
    }

    private static func steps(
        points: [GPXPoint],
        cumulativeDistances: [Double],
        destinationName: String,
        followInstruction: String
    ) -> [NavigationRouteStepV1] {
        let lastIndex = points.count - 1
        let namedIntermediateIndices = points.indices.dropFirst().dropLast()
            .filter { points[$0].name?.isEmpty == false }
            .prefix(NavigationRouteLimitsV1.production.maximumSteps - 2)
        var boundaries = Array(namedIntermediateIndices)
        if boundaries.isEmpty {
            boundaries.append(max(lastIndex - 1, 0))
        }
        if boundaries.last != lastIndex { boundaries.append(lastIndex) }

        var result: [NavigationRouteStepV1] = []
        var startIndex = 0
        for endIndex in boundaries {
            let isFinal = endIndex == lastIndex
            let pointName = points[endIndex].name
            let instruction: String
            let maneuver: ManeuverV1
            if isFinal {
                instruction = "Arrive at \(destinationName)"
                maneuver = .arrive
            } else if let pointName, !pointName.isEmpty {
                instruction = "Continue to \(pointName)"
                maneuver = .straight
            } else {
                instruction = followInstruction
                maneuver = .straight
            }
            result.append(NavigationRouteStepV1(
                id: UInt32(result.count + 1),
                geometryStartIndex: startIndex,
                geometryEndIndex: endIndex,
                instruction: instruction,
                maneuver: maneuver,
                distanceMeters: max(
                    cumulativeDistances[endIndex] -
                        cumulativeDistances[startIndex],
                    0
                )
            ))
            startIndex = endIndex
        }
        return result
    }

    /// Keep every original vertex. Long straight GPX legs can exceed the device
    /// window's signed 16-bit delta even on an ordinary road ride.
    private static func pointsForDevice(_ points: [GPXPoint]) throws -> [GPXPoint] {
        guard let first = points.first else { return [] }
        let limit = NavigationRouteLimitsV1.production.maximumPoints
        var result = [first]
        var total = points.count
        for (previous, next) in zip(points, points.dropFirst()) {
            let a = previous.coordinate
            let b = next.coordinate
            if !NavigationGeometryV1.isRouteWindowDeltaEncodable(from: a, to: b) {
                let dy = b.latitude - a.latitude
                let dx = b.longitude - a.longitude
                // The current device encoding cannot wrap across the antimeridian.
                guard abs(dx) <= 180 else { throw GPXRouteImporterError.invalidRoute }
                // Reserve a microdegree for rounding each inserted vertex.
                let span = max(abs(dx), abs(dy)) * 1_000_000
                let pieces = Int(ceil(span / Double(Int16.max - 1)))
                total += pieces - 1
                guard total <= limit else { throw GPXRouteImporterError.tooManyPoints }
                for i in 1..<pieces {
                    let fraction = Double(i) / Double(pieces)
                    let coordinate = RouteCoordinateV1(
                        latitude: a.latitude + dy * fraction,
                        longitude: a.longitude + dx * fraction
                    )
                    result.append(GPXPoint(coordinate: coordinate, name: nil))
                }
            }
            result.append(next)
        }
        return result
    }

    private static func deduplicated(
        _ points: [RouteCoordinateV1]
    ) -> [RouteCoordinateV1] {
        points.reduce(into: []) { result, point in
            if result.last != point { result.append(point) }
        }
    }

    private static func deduplicated(_ points: [GPXPoint]) -> [GPXPoint] {
        points.reduce(into: []) { result, point in
            if result.last?.coordinate == point.coordinate {
                let kept = result[result.count - 1]
                if kept.name == nil, point.name != nil {
                    result[result.count - 1] = point
                }
                // A repeated coordinate keeps the first recorded height.
                result[result.count - 1].elevation = kept.elevation ?? point.elevation
            } else {
                result.append(point)
            }
        }
    }

    private static func normalizedFallbackName(_ value: String) -> String {
        let base = (value as NSString).deletingPathExtension
        return normalizedLabel(base, fallback: String(localized: "Imported GPX route"))
    }

    private static func normalizedLabel(
        _ value: String?,
        fallback: String
    ) -> String {
        let trimmed = value?.trimmingCharacters(
            in: .whitespacesAndNewlines
        ) ?? ""
        return String((trimmed.isEmpty ? fallback : trimmed).prefix(200))
    }
}

private struct GPXPoint {
    let coordinate: RouteCoordinateV1
    var name: String?
    var elevation: Double? = nil
}

private struct GPXSelection {
    let points: [GPXPoint]
    let name: String?
}

private final class GPXCollector: NSObject, XMLParserDelegate {
    var routeSelections: [GPXSelection] = []
    var trackSelections: [GPXSelection] = []
    var failure: GPXRouteImporterError?

    private var elements: [String] = []
    private var currentRoutePoints: [GPXPoint]?
    private var currentRouteName: String?
    private var currentTrackName: String?
    private var currentTrackSegment: [GPXPoint]?
    private var capturedText = ""
    private var pointCount = 0

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        elements.append(elementName)
        if elementName == "rte" {
            currentRoutePoints = []
            currentRouteName = nil
        } else if elementName == "trk" {
            currentTrackName = nil
        } else if elementName == "trkseg" {
            currentTrackSegment = []
        }
        if elementName == "name" || elementName == "ele" {
            capturedText = ""
        }
        guard elementName == "rtept" || elementName == "trkpt" else {
            return
        }
        guard let latitudeText = attributeDict["lat"],
              let longitudeText = attributeDict["lon"],
              let latitude = Double(latitudeText),
              let longitude = Double(longitudeText) else {
            fail(.invalidCoordinate, parser: parser)
            return
        }
        let coordinate = RouteCoordinateV1(
            latitude: latitude,
            longitude: longitude
        )
        guard coordinate.isValid else {
            fail(.invalidCoordinate, parser: parser)
            return
        }
        pointCount += 1
        guard pointCount <= NavigationRouteLimitsV1.production.maximumPoints
        else {
            fail(.tooManyPoints, parser: parser)
            return
        }
        if elementName == "rtept" {
            currentRoutePoints?.append(GPXPoint(
                coordinate: coordinate,
                name: nil
            ))
        } else {
            currentTrackSegment?.append(GPXPoint(coordinate: coordinate, name: nil))
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elements.last == "name" {
            capturedText.append(string)
        } else if elements.last == "ele", capturedText.utf8.count < 64 {
            capturedText.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        foundInternalEntityDeclarationWithName name: String,
        value: String?
    ) {
        fail(.malformedXML, parser: parser)
    }

    func parser(
        _ parser: XMLParser,
        foundExternalEntityDeclarationWithName name: String,
        publicID: String?,
        systemID: String?
    ) {
        fail(.malformedXML, parser: parser)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let parent = elements.dropLast().last
        if elementName == "ele" {
            // GPX 1.1 <ele> is metres. Unparseable or non-finite text is missing.
            // Decimetre precision matches the saved sidecar exactly.
            let text = capturedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Double(text), parsed.isFinite, abs(parsed) <= 100_000 {
                let value = (parsed * 10).rounded(.toNearestOrAwayFromZero) / 10
                switch parent {
                case "rtept":
                    if let index = currentRoutePoints?.indices.last {
                        currentRoutePoints?[index].elevation = value
                    }
                case "trkpt":
                    if let index = currentTrackSegment?.indices.last {
                        currentTrackSegment?[index].elevation = value
                    }
                default:
                    break
                }
            }
            capturedText = ""
        } else if elementName == "name" {
            let value = String(capturedText.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).prefix(200))
            if !value.isEmpty {
                switch parent {
                case "rtept":
                    if let index = currentRoutePoints?.indices.last {
                        currentRoutePoints?[index].name = value
                    }
                case "rte":
                    currentRouteName = currentRouteName ?? value
                case "trk":
                    currentTrackName = currentTrackName ?? value
                default:
                    break
                }
            }
            capturedText = ""
        } else if elementName == "rte", let currentRoutePoints {
            routeSelections.append(GPXSelection(
                points: currentRoutePoints,
                name: currentRouteName
            ))
            self.currentRoutePoints = nil
            currentRouteName = nil
        } else if elementName == "trkseg", let currentTrackSegment {
            trackSelections.append(GPXSelection(
                points: currentTrackSegment,
                name: currentTrackName
            ))
            self.currentTrackSegment = nil
        } else if elementName == "trk" {
            currentTrackName = nil
        }
        if elements.last == elementName { elements.removeLast() }
    }

    private func fail(
        _ error: GPXRouteImporterError,
        parser: XMLParser
    ) {
        failure = error
        parser.abortParsing()
    }
}
