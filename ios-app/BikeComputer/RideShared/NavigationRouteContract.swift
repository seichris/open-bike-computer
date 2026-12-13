import Foundation

nonisolated struct RouteCoordinateV1: Codable, Equatable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double

    var isValid: Bool {
        latitude.isFinite && longitude.isFinite &&
            (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }
}

nonisolated struct RouteEndpointV1: Codable, Equatable {
    let coordinate: RouteCoordinateV1
    let label: String
}

nonisolated struct RouteBoundsV1: Codable, Equatable {
    let south: Double
    let west: Double
    let north: Double
    let east: Double

    static func enclosing(_ points: [RouteCoordinateV1]) -> RouteBoundsV1? {
        guard let first = points.first else { return nil }
        return points.dropFirst().reduce(
            RouteBoundsV1(
                south: first.latitude,
                west: first.longitude,
                north: first.latitude,
                east: first.longitude
            )
        ) { bounds, point in
            RouteBoundsV1(
                south: min(bounds.south, point.latitude),
                west: min(bounds.west, point.longitude),
                north: max(bounds.north, point.latitude),
                east: max(bounds.east, point.longitude)
            )
        }
    }

    var isValid: Bool {
        [south, west, north, east].allSatisfy(\.isFinite) &&
            (-90...90).contains(south) && (-90...90).contains(north) &&
            (-180...180).contains(west) && (-180...180).contains(east) &&
            south <= north && west <= east
    }
}

nonisolated enum RouteTransportTypeV1: String, Codable, Equatable {
    case cycling
}

nonisolated enum ManeuverV1: String, Codable, CaseIterable, Equatable {
    case straight
    case slightLeft
    case left
    case sharpLeft
    case slightRight
    case right
    case sharpRight
    case uTurn
    case roundabout
    case arrive
    case unknown

    var deviceIconID: Int {
        switch self {
        case .slightLeft, .left, .sharpLeft:
            2
        case .slightRight, .right, .sharpRight:
            3
        case .uTurn:
            4
        case .straight, .roundabout, .arrive, .unknown:
            1
        }
    }
}

/// What a step asks of the rider. With the street, the roundabout exit and
/// the special cases in `NavigationTurnV1`, the sentence is written from the
/// instruction templates in the reader's language when it is shown, spoken
/// or sent to the Bicino (`NavigationInstructionWriterV1`).
nonisolated enum NavigationTurnKindV1: String, CaseIterable, Hashable, Sendable {
    /// The first step: the rider sets off, in `heading` when it is known.
    case depart
    /// A step the rider walks, pushing the bike (after a ferry, on a
    /// pedestrian way), in `heading` when it is known.
    case walk
    /// Go on ahead ("Continue").
    case straight
    case bearLeft
    case bearRight
    case left
    case right
    case sharpLeft
    case sharpRight
    case uTurn
    /// Stay on the left branch of a fork.
    case keepLeft
    case keepRight
    case merge
    /// Into a roundabout; `exit` names the exit to take when it is known.
    case roundabout
    /// Apple Maps' roundabout forms that give a direction instead of an exit.
    case roundaboutStraight
    case roundaboutLeft
    case roundaboutRight
    /// Out of the roundabout the rider is in.
    case exitRoundabout
    case ferry
    case arrive
    case arriveLeft
    case arriveRight
    /// A named stop of a planned route, or the named end of an imported
    /// one; `place` is the name.
    case arriveAt
    /// A planned stop the rider set with a dropped pin or at their
    /// location; the app's own name for it is written in the reader's
    /// language.
    case arriveAtDroppedPin
    case arriveAtCurrentLocation
    /// An imported route's named point, a cue rather than a stop.
    case continueTo
    /// A stretch of an imported route with no named point.
    case followGPXRoute
    case followStravaRoute
    /// The end of a bike detour, back on the saved route.
    case rejoinRoute

    /// The arrow for this kind. A step may still carry another one: a
    /// planned stop is passed straight through, a detour's rejoin points
    /// the way onto the saved route.
    var maneuver: ManeuverV1 {
        switch self {
        case .depart, .walk, .straight, .merge, .exitRoundabout, .ferry, .continueTo,
             .followGPXRoute, .followStravaRoute, .rejoinRoute:
            .straight
        case .bearLeft, .keepLeft: .slightLeft
        case .bearRight, .keepRight: .slightRight
        case .left: .left
        case .right: .right
        case .sharpLeft: .sharpLeft
        case .sharpRight: .sharpRight
        case .uTurn: .uTurn
        case .roundabout, .roundaboutStraight, .roundaboutLeft, .roundaboutRight: .roundabout
        case .arrive, .arriveLeft, .arriveRight, .arriveAt, .arriveAtDroppedPin,
             .arriveAtCurrentLocation: .arrive
        }
    }

    /// A direction can keep the rider on a road whose course changes.
    var canStayOnStreet: Bool {
        switch self {
        case .bearLeft, .bearRight, .left, .right, .sharpLeft, .sharpRight, .keepLeft, .keepRight, .uTurn, .merge:
            true
        default:
            false
        }
    }

    /// A planned route's stop, passed straight through when it is not the end.
    var isStopArrival: Bool {
        self == .arriveAt || self == .arriveAtDroppedPin || self == .arriveAtCurrentLocation
    }

    /// The kind an arrow stands for when nothing more is known.
    init(maneuver: ManeuverV1) {
        switch maneuver {
        case .straight, .unknown: self = .straight
        case .slightLeft: self = .bearLeft
        case .left: self = .left
        case .sharpLeft: self = .sharpLeft
        case .slightRight: self = .bearRight
        case .right: self = .right
        case .sharpRight: self = .sharpRight
        case .uTurn: self = .uTurn
        case .roundabout: self = .roundabout
        case .arrive: self = .arrive
        }
    }
}

/// A compass direction, in the order of the templates' `compassHeadings`.
nonisolated enum NavigationCompassHeadingV1: Int, CaseIterable, Hashable, Sendable {
    case north, northeast, east, southeast, south, southwest, west, northwest

    /// "north", "southeast": the English word, as the route service and
    /// Apple Maps write it.
    init?(english word: String) {
        let lower = word.lowercased()
        guard let heading = Self.allCases.first(where: {
            NavigationInstructionTemplatesV1.compassHeading($0, in: .english) == lower
        }) else { return nil }
        self = heading
    }
}

/// A step's instruction as data. A route stores it as the step's English
/// sentence, written from the templates (`NavigationRouteStepV1`), so
/// archives keep the form every app version reads; the data is read back
/// from that sentence.
nonisolated struct NavigationTurnV1: Equatable, Hashable, Sendable {
    /// Longest street or place name kept, in Unicode scalars (the route
    /// service sends at most 256; the server checks the same count).
    static let maximumNameCharacters = 256
    static let exitRange = 1...10

    var kind: NavigationTurnKindV1
    /// The street after this action ("/" joins a street's names).
    var street: String?
    /// The route explicitly asks the rider to stay on the same road. Stored
    /// in the English sentence alongside the other guidance details.
    var staysOnStreet: Bool
    /// The roundabout exit to take, counted from the entry.
    var exit: Int?
    /// The stop or point `arriveAt` and `continueTo` name, where a ferry
    /// goes, or where a U-turn without a street is made.
    var place: String?
    /// The compass direction a `depart` or `walk` step sets off in.
    var heading: NavigationCompassHeadingV1?
    /// The place or road the step heads for, from the road signs.
    var toward: String?
    /// The turn is made by crossing the road at a pedestrian crossing.
    var usesCrosswalk: Bool
    /// The route starts on foot for this long, said before the step.
    var walkBeforeMeters: Double?
    /// A walk of this length begins where the step ends, said after it.
    var walkAfterMeters: Double?
    /// A saved sentence no reader understands (an earlier app version's
    /// Apple Maps step in a language the readers do not know). It is shown,
    /// spoken and sent as it is, in place of a sentence from the templates;
    /// `kind` is only the step's arrow.
    var verbatim: String?

    init(
        kind: NavigationTurnKindV1,
        street: String? = nil,
        staysOnStreet: Bool = false,
        exit: Int? = nil,
        place: String? = nil,
        heading: NavigationCompassHeadingV1? = nil,
        toward: String? = nil,
        usesCrosswalk: Bool = false,
        walkBeforeMeters: Double? = nil,
        walkAfterMeters: Double? = nil,
        verbatim: String? = nil
    ) {
        self.kind = kind
        self.street = Self.name(street)
        self.staysOnStreet = kind.canStayOnStreet && staysOnStreet
        self.exit = exit.flatMap { Self.exitRange.contains($0) ? $0 : nil }
        self.place = Self.name(place)
        self.heading = heading
        self.toward = Self.name(toward)
        self.usesCrosswalk = usesCrosswalk
        self.walkBeforeMeters = walkBeforeMeters
        self.walkAfterMeters = walkAfterMeters
        self.verbatim = verbatim.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    /// A usable name: trimmed, nonempty and not longer than the route
    /// contract keeps.
    static func name(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.unicodeScalars.count <= maximumNameCharacters else { return nil }
        return trimmed
    }

    static func validWalkMeters(_ value: Double) -> Bool {
        value.isFinite && value > 0 && value <= 1_000_000
    }

    var isValid: Bool {
        (street.map { Self.name($0) == $0 } ?? true) &&
            (place.map { Self.name($0) == $0 } ?? true) &&
            (toward.map { Self.name($0) == $0 } ?? true) &&
            (exit.map { Self.exitRange.contains($0) } ?? true) &&
            [walkBeforeMeters, walkAfterMeters].allSatisfy { meters in
                meters.map(Self.validWalkMeters) ?? true
            }
    }
}

nonisolated struct NavigationRouteStepV1: Codable, Equatable, Identifiable {
    let id: UInt32
    let geometryStartIndex: Int
    let geometryEndIndex: Int
    /// The step's sentence. A step made from data stores the English
    /// sentence the templates write (`NavigationInstructionWriterV1
    /// .storedSentence`), which `resolvedTurn` reads back exactly; a step
    /// saved earlier keeps the provider's sentence, which it reads as well
    /// as it can. The data itself is never stored, so a route archive has
    /// the same fields for every app version.
    let instruction: String
    let maneuver: ManeuverV1
    let distanceMeters: Double

    /// A step whose sentence is given as is.
    init(
        id: UInt32,
        geometryStartIndex: Int,
        geometryEndIndex: Int,
        instruction: String,
        maneuver: ManeuverV1,
        distanceMeters: Double
    ) {
        self.id = id
        self.geometryStartIndex = geometryStartIndex
        self.geometryEndIndex = geometryEndIndex
        self.instruction = instruction
        self.maneuver = maneuver
        self.distanceMeters = distanceMeters
    }

    /// A step written from its data: the English sentence from the
    /// templates and, unless given, the kind's arrow.
    init(
        id: UInt32,
        geometryStartIndex: Int,
        geometryEndIndex: Int,
        turn: NavigationTurnV1,
        maneuver: ManeuverV1? = nil,
        distanceMeters: Double
    ) {
        self.init(
            id: id,
            geometryStartIndex: geometryStartIndex,
            geometryEndIndex: geometryEndIndex,
            instruction: NavigationInstructionWriterV1.storedSentence(for: turn),
            maneuver: maneuver ?? turn.kind.maneuver,
            distanceMeters: distanceMeters
        )
    }

    /// The same step over other geometry or with another arrow; the
    /// sentence goes with it.
    func with(
        id: UInt32? = nil,
        geometryStartIndex: Int? = nil,
        geometryEndIndex: Int? = nil,
        maneuver: ManeuverV1? = nil,
        distanceMeters: Double? = nil
    ) -> NavigationRouteStepV1 {
        NavigationRouteStepV1(
            id: id ?? self.id,
            geometryStartIndex: geometryStartIndex ?? self.geometryStartIndex,
            geometryEndIndex: geometryEndIndex ?? self.geometryEndIndex,
            instruction: instruction,
            maneuver: maneuver ?? self.maneuver,
            distanceMeters: distanceMeters ?? self.distanceMeters
        )
    }

    /// Older Apple Maps steps could store a straight placeholder beside
    /// a recognized local turn. Correct only that placeholder for guidance.
    /// Keep deliberate arrows at stops and rejoins, and keep the V1 hash.
    func guidanceManeuver(for turn: NavigationTurnV1) -> ManeuverV1 {
        guard maneuver == .straight || maneuver == .unknown else { return maneuver }
        switch turn.kind.maneuver {
        case .slightLeft, .left, .sharpLeft, .slightRight, .right, .sharpRight, .uTurn:
            return turn.kind.maneuver
        default:
            return maneuver
        }
    }

    /// The step as data, read from its sentence (`NavigationTurnReaderV1
    /// .turn(fromStored:maneuver:isFirstStep:)`).
    var resolvedTurn: NavigationTurnV1 {
        NavigationTurnReaderV1.turn(fromStored: instruction, maneuver: maneuver, isFirstStep: geometryStartIndex == 0)
    }
}

nonisolated enum RouteStorageScopeV1: String, Codable, Equatable {
    case activeOnly
    case durable
    /// A user-selected route stored on iPhone, not eligible for Watch transfer.
    case phoneOnly
}

nonisolated struct RouteProviderMetadataV1: Codable, Equatable {
    let providerID: String
    let attribution: String
    let storageScope: RouteStorageScopeV1
}

nonisolated struct RouteSourceReferenceV1: Codable, Equatable, Sendable {
    let providerID: String
    let externalRouteID: String
    let canonicalURL: String
}

nonisolated struct NavigationRouteV1: Codable, Equatable, Identifiable {
    static let schemaVersion: UInt16 = 1

    let id: UUID
    let revision: UInt32
    let provider: RouteProviderMetadataV1
    let sourceReference: RouteSourceReferenceV1?
    let localeIdentifier: String
    let transportType: RouteTransportTypeV1
    let source: RouteEndpointV1
    let destination: RouteEndpointV1
    let bounds: RouteBoundsV1
    let distanceMeters: Double
    let expectedTravelTimeSeconds: Double?
    let name: String?
    let points: [RouteCoordinateV1]
    let steps: [NavigationRouteStepV1]
    let normalizationVersion: UInt16

    var routeID: UUID { id }

    init(
        id: UUID,
        revision: UInt32,
        provider: RouteProviderMetadataV1,
        sourceReference: RouteSourceReferenceV1? = nil,
        localeIdentifier: String,
        transportType: RouteTransportTypeV1,
        source: RouteEndpointV1,
        destination: RouteEndpointV1,
        bounds: RouteBoundsV1,
        distanceMeters: Double,
        expectedTravelTimeSeconds: Double?,
        name: String?,
        points: [RouteCoordinateV1],
        steps: [NavigationRouteStepV1],
        normalizationVersion: UInt16
    ) {
        self.id = id
        self.revision = revision
        self.provider = provider
        self.sourceReference = sourceReference
        self.localeIdentifier = localeIdentifier
        self.transportType = transportType
        self.source = source
        self.destination = destination
        self.bounds = bounds
        self.distanceMeters = distanceMeters
        self.expectedTravelTimeSeconds = expectedTravelTimeSeconds
        self.name = name
        self.points = points
        self.steps = steps
        self.normalizationVersion = normalizationVersion
    }
}

nonisolated struct NavigationRouteLimitsV1: Equatable {
    static let production = NavigationRouteLimitsV1(
        maximumPoints: 50_000,
        maximumSteps: 2_000,
        maximumEncodedBytes: 4 * 1_024 * 1_024
    )

    let maximumPoints: Int
    let maximumSteps: Int
    let maximumEncodedBytes: Int
}

nonisolated enum NavigationRouteValidationError: Error, Equatable, CustomStringConvertible {
    case invalidRouteID
    case invalidRevision
    case invalidProvider
    case invalidSourceReference
    case invalidLocale
    case invalidEndpoint
    case invalidBounds
    case invalidDistance
    case invalidTravelTime
    case invalidNormalizationVersion
    case emptyGeometry
    case insufficientGeometry
    case tooManyPoints
    case invalidCoordinate(index: Int)
    case tooManySteps
    case emptySteps
    case duplicateStepID(UInt32)
    case invalidStepRange(index: Int)
    case backwardStepRange(index: Int)
    case discontinuousStepRange(index: Int)
    case invalidStepDistance(index: Int)
    case invalidInstruction(index: Int)
    case endpointGeometryMismatch
    case unencodableGeometrySegment(index: Int)
    case boundsMismatch

    var description: String {
        switch self {
        case .invalidRouteID: "Invalid route ID"
        case .invalidRevision: "Invalid route revision"
        case .invalidProvider: "Invalid route provider metadata"
        case .invalidSourceReference: "Invalid route source reference"
        case .invalidLocale: "Invalid route locale"
        case .invalidEndpoint: "Invalid route endpoint"
        case .invalidBounds: "Invalid route bounds"
        case .invalidDistance: "Invalid route distance"
        case .invalidTravelTime: "Invalid route travel time"
        case .invalidNormalizationVersion: "Invalid coordinate normalization version"
        case .emptyGeometry: "Route geometry is empty"
        case .insufficientGeometry: "Route geometry needs at least two distinct points"
        case .tooManyPoints: "Route has too many geometry points"
        case .invalidCoordinate(let index): "Invalid route coordinate at index \(index)"
        case .tooManySteps: "Route has too many steps"
        case .emptySteps: "Route has no navigation steps"
        case .duplicateStepID(let id): "Duplicate route step ID \(id)"
        case .invalidStepRange(let index): "Invalid geometry range for step \(index)"
        case .backwardStepRange(let index): "Backward or overlapping geometry range for step \(index)"
        case .discontinuousStepRange(let index): "Discontinuous geometry range for step \(index)"
        case .invalidStepDistance(let index): "Invalid distance for step \(index)"
        case .invalidInstruction(let index): "Invalid instruction for step \(index)"
        case .endpointGeometryMismatch: "Route endpoints do not match route geometry"
        case .unencodableGeometrySegment(let index): "Route geometry segment \(index) exceeds the device delta range"
        case .boundsMismatch: "Route bounds do not enclose its geometry"
        }
    }
}

nonisolated extension NavigationRouteV1 {
    func validate(limits: NavigationRouteLimitsV1 = .production) throws {
        guard id != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) else {
            throw NavigationRouteValidationError.invalidRouteID
        }
        guard revision > 0 else { throw NavigationRouteValidationError.invalidRevision }
        guard !provider.providerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              provider.providerID.utf8.count <= 128,
              !provider.attribution.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              provider.attribution.utf8.count <= 512,
              RouteProviderPolicyV1.hasConsistentKnownPolicy(provider) else {
            throw NavigationRouteValidationError.invalidProvider
        }
        guard RouteProviderPolicyV1.hasConsistentSourceReference(
            sourceReference,
            for: provider
        ) else {
            throw NavigationRouteValidationError.invalidSourceReference
        }
        guard !localeIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              localeIdentifier.utf8.count <= 128 else {
            throw NavigationRouteValidationError.invalidLocale
        }
        guard source.coordinate.isValid, destination.coordinate.isValid,
              !source.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              source.label.utf8.count <= 1_024,
              !destination.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              destination.label.utf8.count <= 1_024 else {
            throw NavigationRouteValidationError.invalidEndpoint
        }
        guard bounds.isValid else { throw NavigationRouteValidationError.invalidBounds }
        guard distanceMeters.isFinite, distanceMeters > 0 else {
            throw NavigationRouteValidationError.invalidDistance
        }
        if let expectedTravelTimeSeconds {
            guard expectedTravelTimeSeconds.isFinite, expectedTravelTimeSeconds > 0 else {
                throw NavigationRouteValidationError.invalidTravelTime
            }
        }
        guard normalizationVersion > 0 else {
            throw NavigationRouteValidationError.invalidNormalizationVersion
        }
        guard !points.isEmpty else { throw NavigationRouteValidationError.emptyGeometry }
        guard points.count >= 2,
              zip(points, points.dropFirst()).contains(where: { pair in
                  pair.0 != pair.1
              }) else {
            throw NavigationRouteValidationError.insufficientGeometry
        }
        guard points.count <= limits.maximumPoints else {
            throw NavigationRouteValidationError.tooManyPoints
        }
        for (index, point) in points.enumerated() where !point.isValid {
            throw NavigationRouteValidationError.invalidCoordinate(index: index)
        }
        guard source.coordinate == points.first,
              destination.coordinate == points.last else {
            throw NavigationRouteValidationError.endpointGeometryMismatch
        }
        for index in 0..<(points.count - 1) where
            !NavigationGeometryV1.isRouteWindowDeltaEncodable(
                from: points[index],
                to: points[index + 1]
            ) {
            throw NavigationRouteValidationError.unencodableGeometrySegment(index: index)
        }
        guard steps.count <= limits.maximumSteps else {
            throw NavigationRouteValidationError.tooManySteps
        }
        guard !steps.isEmpty else { throw NavigationRouteValidationError.emptySteps }

        var stepIDs = Set<UInt32>()
        var previousEndIndex: Int?
        for (index, step) in steps.enumerated() {
            guard stepIDs.insert(step.id).inserted else {
                throw NavigationRouteValidationError.duplicateStepID(step.id)
            }
            guard step.geometryStartIndex >= 0,
                  step.geometryEndIndex >= step.geometryStartIndex,
                  step.geometryEndIndex < points.count else {
                throw NavigationRouteValidationError.invalidStepRange(index: index)
            }
            if let previousEndIndex {
                if step.geometryStartIndex < previousEndIndex {
                    throw NavigationRouteValidationError.backwardStepRange(index: index)
                }
                if step.geometryStartIndex != previousEndIndex {
                    throw NavigationRouteValidationError.discontinuousStepRange(index: index)
                }
            } else if step.geometryStartIndex != 0 {
                throw NavigationRouteValidationError.discontinuousStepRange(index: index)
            }
            previousEndIndex = step.geometryEndIndex
            guard step.distanceMeters.isFinite, step.distanceMeters >= 0 else {
                throw NavigationRouteValidationError.invalidStepDistance(index: index)
            }
            guard !step.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  step.instruction.utf8.count <= 1_024 else {
                throw NavigationRouteValidationError.invalidInstruction(index: index)
            }
        }
        guard previousEndIndex == points.count - 1 else {
            throw NavigationRouteValidationError.discontinuousStepRange(
                index: steps.count - 1
            )
        }

        guard let measuredBounds = RouteBoundsV1.enclosing(points),
              bounds.south <= measuredBounds.south,
              bounds.west <= measuredBounds.west,
              bounds.north >= measuredBounds.north,
              bounds.east >= measuredBounds.east else {
            throw NavigationRouteValidationError.boundsMismatch
        }
    }
}
