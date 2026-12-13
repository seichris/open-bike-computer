import Foundation

/// Wire contract of `POST /v1/bicycle-detours` (see docs/saved-route-detours.md).
/// The request carries exactly two coordinates: the rider and one rejoin point.
nonisolated enum BicycleDetourServiceContractV1 {
    static let requestSchema = "bicino-bicycle-detour-request-v1"
    static let responseSchema = "bicino-bicycle-detour-response-v1"
    static let path = "/v1/bicycle-detours"
    static let maximumResponseBytes = 2 * 1_024 * 1_024
}

nonisolated struct BicycleDetourServiceRequestV1: Codable, Equatable, Sendable {
    nonisolated struct Origin: Codable, Equatable, Sendable {
        let latitudeE6: Int32
        let longitudeE6: Int32
        let courseDegrees: Double?
    }

    nonisolated struct Rejoin: Codable, Equatable, Sendable {
        let latitudeE6: Int32
        let longitudeE6: Int32
    }

    let schema: String
    let requestId: String
    let origin: Origin
    let rejoin: Rejoin
    let routeSource: String
    let locale: String

    init(
        origin: RouteCoordinateV1,
        courseDegrees: Double?,
        rejoin: RouteCoordinateV1,
        routeSource: String,
        localeIdentifier: String,
        requestID: UUID = UUID()
    ) {
        schema = BicycleDetourServiceContractV1.requestSchema
        requestId = requestID.uuidString.lowercased()
        self.origin = Origin(
            latitudeE6: Self.microdegrees(origin.latitude),
            longitudeE6: Self.microdegrees(origin.longitude),
            courseDegrees: courseDegrees.map { ($0 * 10).rounded() / 10 }
        )
        self.rejoin = Rejoin(
            latitudeE6: Self.microdegrees(rejoin.latitude),
            longitudeE6: Self.microdegrees(rejoin.longitude)
        )
        self.routeSource = routeSource
        locale = Self.languageTag(localeIdentifier)
    }

    static func microdegrees(_ value: Double) -> Int32 {
        Int32(clamping: Int64((value * 1_000_000).rounded()))
    }

    /// "en_AE@calendar=…" → "en-AE"; anything unusable → "en-US".
    static func languageTag(_ identifier: String) -> String {
        let base = identifier.split(separator: "@").first.map(String.init) ?? ""
        let tag = base.replacingOccurrences(of: "_", with: "-")
        let parts = tag.split(separator: "-")
        guard let language = parts.first, (2...3).contains(language.count),
              language.allSatisfy({ $0.isASCII && $0.isLetter }),
              parts.dropFirst().allSatisfy({ (2...8).contains($0.count) && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }),
              parts.count <= 4, tag.count <= 35 else { return "en-US" }
        return tag
    }
}

nonisolated struct BicycleDetourServiceResponseV1: Codable, Equatable, Sendable {
    nonisolated struct Provider: Codable, Equatable, Sendable {
        let id: String
        let attribution: String
    }

    nonisolated struct Maneuver: Codable, Equatable, Sendable {
        let type: Int
        let instruction: String
        let beginShapeIndex: Int
        let endShapeIndex: Int
        let lengthMeters: Double
        let timeSeconds: Double
        let bearingBefore: Int?
        let bearingAfter: Int?
        /// How the rider covers a maneuver that is not ridden: "walk" or
        /// "ferry" (docs/bicycle-routes.md). A ridden maneuver has none.
        var mode: String? = nil
        /// The street the maneuver turns onto, in the request locale's
        /// script ("/" joins its names). Absent on an unnamed way, from an
        /// older server and in routes saved before the field existed.
        var street: String? = nil
        /// On entering a roundabout (type 26): the exit to take, 1 to 10.
        var exit: Int? = nil

        static let walkMode = "walk"
        static let ferryMode = "ferry"
    }

    nonisolated struct Route: Codable, Equatable, Sendable {
        let provider: Provider
        let travelMode: String
        let distanceMeters: Double
        let durationSeconds: Double
        /// `[latitudeE6, longitudeE6]` in travel order.
        let pointsE6: [[Int32]]
        let maneuvers: [Maneuver]
    }

    let schema: String
    let status: String
    let route: Route?
    let reason: String?
}

nonisolated enum BicycleDetourServiceConversionError: Error, Equatable {
    case invalidResponse
    case notBicycle
}

/// Turns the service's Valhalla bicycle route into an active-only route.
nonisolated enum BicycleDetourServiceConversionV1 {
    static func route(
        from response: BicycleDetourServiceResponseV1.Route,
        localeIdentifier: String
    ) throws -> NavigationRouteV1 {
        try route(
            from: response,
            sourceLabel: "Current Location",
            destinationLabel: SavedRouteDetourRouteV1.destinationLabel,
            localeIdentifier: localeIdentifier
        )
    }

    /// The same conversion with the leg's own end labels, for a Create a
    /// Route leg from `POST /v1/bicycle-routes`. The last step keeps
    /// Valhalla's arrival maneuver, like a MapKit leg.
    ///
    /// Each step keeps its maneuver as data (`NavigationTurnV1`): the kind
    /// from Valhalla's `type` and `mode`, the street and the exit from the
    /// maneuver's `street` and `exit`, or read from its English sentence
    /// when a maneuver lacks them. The app writes the sentence itself.
    ///
    /// Valhalla's text says "Walk" only on a route's first maneuver and on
    /// the one off a ferry: 102 m on foot over a bridge reads "Continue on
    /// Ponte Vecchio." With `walkNotices`, the step a rider reads on
    /// reaching a walk of at least `minimumWalkNoticeMeters` also says to
    /// walk the bike for that length, and a route that starts with such a
    /// walk opens with it.
    static func route(
        from response: BicycleDetourServiceResponseV1.Route,
        sourceLabel: String,
        destinationLabel: String,
        localeIdentifier: String,
        walkNotices: Bool = false
    ) throws -> NavigationRouteV1 {
        guard response.travelMode == "bicycle",
              response.provider == BicycleDetourServiceResponseV1.Provider(
                id: RouteProviderPolicyV1.valhallaDetour.providerID,
                attribution: RouteProviderPolicyV1.valhallaDetour.attribution
              ) else {
            throw BicycleDetourServiceConversionError.notBicycle
        }
        let points = try response.pointsE6.map { pair -> RouteCoordinateV1 in
            guard pair.count == 2 else { throw BicycleDetourServiceConversionError.invalidResponse }
            let point = RouteCoordinateV1(latitude: Double(pair[0]) / 1_000_000, longitude: Double(pair[1]) / 1_000_000)
            guard point.isValid else { throw BicycleDetourServiceConversionError.invalidResponse }
            return point
        }
        let maneuvers = response.maneuvers
        guard points.count >= 2, maneuvers.count >= 2,
              let first = points.first, let last = points.last,
              let bounds = RouteBoundsV1.enclosing(points) else {
            throw BicycleDetourServiceConversionError.invalidResponse
        }
        var previousEnd = 0
        for maneuver in maneuvers {
            guard maneuver.beginShapeIndex == previousEnd,
                  maneuver.endShapeIndex >= maneuver.beginShapeIndex,
                  maneuver.endShapeIndex < points.count else {
                throw BicycleDetourServiceConversionError.invalidResponse
            }
            previousEnd = maneuver.endShapeIndex
        }
        guard previousEnd == points.count - 1 else { throw BicycleDetourServiceConversionError.invalidResponse }
        // Valhalla states each instruction where its maneuver begins; a route
        // step ends at its maneuver. Step j covers maneuver j's geometry and
        // announces maneuver j + 1. The final (arrival) maneuver only names
        // the last step, which becomes "Rejoin saved route".
        var steps: [NavigationRouteStepV1] = []
        for index in 0..<(maneuvers.count - 1) {
            let geometry = maneuvers[index]
            let action = maneuvers[index + 1]
            var stepTurn = turn(for: action, after: geometry)
            if walkNotices {
                let walk = BicycleDetourServiceResponseV1.Maneuver.walkMode
                // The route starts on foot: no earlier step can say so.
                if index == 0, geometry.mode == walk {
                    stepTurn.walkBeforeMeters = walkMeters(from: 0, in: maneuvers)
                }
                // A walk begins where this step ends.
                if action.mode == walk, geometry.mode != walk {
                    stepTurn.walkAfterMeters = walkMeters(from: index + 1, in: maneuvers)
                }
            }
            steps.append(NavigationRouteStepV1(
                id: UInt32(steps.count + 1),
                geometryStartIndex: geometry.beginShapeIndex,
                geometryEndIndex: geometry.endShapeIndex,
                turn: stepTurn,
                maneuver: maneuver(forValhallaType: action.type),
                distanceMeters: max(geometry.lengthMeters, 0)
            ))
        }
        let measured = NavigationGeometryV1.cumulativeDistances(for: points).last ?? 0
        let route = NavigationRouteV1(
            id: UUID(),
            revision: 1,
            provider: RouteProviderPolicyV1.valhallaDetour,
            localeIdentifier: localeIdentifier,
            transportType: .cycling,
            source: RouteEndpointV1(coordinate: first, label: sourceLabel),
            destination: RouteEndpointV1(coordinate: last, label: destinationLabel),
            bounds: bounds,
            distanceMeters: response.distanceMeters > 0 ? response.distanceMeters : max(measured, 1),
            expectedTravelTimeSeconds: response.durationSeconds > 0 ? response.durationSeconds : nil,
            name: nil,
            points: points,
            steps: steps,
            normalizationVersion: 1
        )
        try route.validate()
        return route
    }

    /// A walk shorter than this is a connector a rider rolls or steps
    /// through (the survey's median push is 30 m); it gets no notice and no
    /// mark on the map.
    static let minimumWalkNoticeMeters = 50.0

    /// The data of the step that announces `action`, the maneuver at the
    /// end of `geometry`. The service's `street` and `exit` come first; a
    /// maneuver without them (a route saved earlier, an older server) has
    /// them read from its English sentence, as Apple Maps steps are. The
    /// sentence also gives what has no field: the heading a ride or walk
    /// sets off in, a sign's destination, a ferry's name and the crossing
    /// street of a U-turn.
    static func turn(
        for action: BicycleDetourServiceResponseV1.Maneuver,
        after geometry: BicycleDetourServiceResponseV1.Maneuver
    ) -> NavigationTurnV1 {
        let ferry = BicycleDetourServiceResponseV1.Maneuver.ferryMode
        let boardsFerry = action.type == 28 || (action.mode == ferry && geometry.mode != ferry)
        let read = NavigationTurnReaderV1.providerTurn(
            fromEnglish: action.instruction,
            maneuver: maneuver(forValhallaType: action.type)
        )
        var kind = boardsFerry ? .ferry : turnKind(forValhallaType: action.type)
        // "Walk south on the walkway" off a ferry, "Bike north on Main Street".
        if kind == .depart || kind == .straight, read.kind == .depart || read.kind == .walk, read.heading != nil {
            kind = read.kind
        }
        if kind == .depart, action.mode == BicycleDetourServiceResponseV1.Maneuver.walkMode { kind = .walk }
        let exit = kind == .roundabout ? action.exit ?? read.exit : nil
        let street = NavigationTurnV1.name(action.street) ?? read.street
        return NavigationTurnV1(
            kind: kind,
            street: street,
            staysOnStreet: read.staysOnStreet,
            exit: exit,
            // A ferry's destination; the crossing street a U-turn is made at.
            place: kind == .ferry || (kind == .uTurn && street == nil) ? read.place : nil,
            heading: kind == .depart || kind == .walk ? read.heading : nil,
            toward: read.toward
        )
    }

    /// Valhalla `TripDirections.Maneuver.Type` → the kind of instruction.
    static func turnKind(forValhallaType type: Int) -> NavigationTurnKindV1 {
        switch type {
        case 1, 2, 3: .depart
        case 4: .arrive
        case 5: .arriveRight
        case 6: .arriveLeft
        case 9, 18, 20: .bearRight
        case 10: .right
        case 11: .sharpRight
        case 12, 13: .uTurn
        case 14: .sharpLeft
        case 15: .left
        case 16, 19, 21: .bearLeft
        case 23: .keepRight
        case 24: .keepLeft
        case 25, 37, 38: .merge
        case 26: .roundabout
        case 27: .exitRoundabout
        case 28: .ferry
        default: .straight
        }
    }

    /// The length of the walk that begins at `start`, when it is long enough
    /// to tell the rider about.
    private static func walkMeters(
        from start: Int,
        in maneuvers: [BicycleDetourServiceResponseV1.Maneuver]
    ) -> Double? {
        let meters = maneuvers[start...]
            .prefix { $0.mode == BicycleDetourServiceResponseV1.Maneuver.walkMode }
            .reduce(0) { $0 + max($1.lengthMeters, 0) }
        return meters >= minimumWalkNoticeMeters ? meters : nil
    }

    /// Valhalla `TripDirections.Maneuver.Type` → the shared maneuver set.
    static func maneuver(forValhallaType type: Int) -> ManeuverV1 {
        switch type {
        case 9, 18, 20, 23, 37: .slightRight
        case 10: .right
        case 11: .sharpRight
        case 12, 13: .uTurn
        case 14: .sharpLeft
        case 15: .left
        case 16, 19, 21, 24, 38: .slightLeft
        case 26: .roundabout
        case 4, 5, 6: .arrive
        default: .straight
        }
    }
}

/// One HTTP answer from the detour endpoint.
nonisolated struct BicycleDetourHTTPResponseV1: Equatable, Sendable {
    let statusCode: Int
    let cacheControl: String?
    let contentType: String?
    let retryAfter: String?
    let body: Data

    init(statusCode: Int, cacheControl: String?, contentType: String?, retryAfter: String?, body: Data) {
        self.statusCode = statusCode
        self.cacheControl = cacheControl
        self.contentType = contentType
        self.retryAfter = retryAfter
        self.body = body
    }
}

nonisolated enum BicycleDetourServiceDecoderV1 {
    /// Validates the HTTP answer and maps it to a provider outcome.
    static func outcome(
        for response: BicycleDetourHTTPResponseV1,
        localeIdentifier: String
    ) -> BicycleDetourOutcomeV1 {
        let retryAfter = response.retryAfter.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .map { min(max($0, 1), 3_600) }
        switch response.statusCode {
        case 200:
            break
        case 429, 503:
            return .unavailable(.serviceError, retryAfterSeconds: retryAfter)
        default:
            return .unavailable(.serviceError, retryAfterSeconds: nil)
        }
        let mediaType = (response.contentType ?? "").split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        guard response.cacheControl?.lowercased() == "private, no-store",
              mediaType == "application/json",
              response.body.count <= BicycleDetourServiceContractV1.maximumResponseBytes,
              let decoded = try? JSONDecoder().decode(BicycleDetourServiceResponseV1.self, from: response.body),
              decoded.schema == BicycleDetourServiceContractV1.responseSchema else {
            return .unavailable(.serviceError, retryAfterSeconds: nil)
        }
        switch decoded.status {
        case "ready":
            guard let route = decoded.route,
                  let converted = try? BicycleDetourServiceConversionV1.route(
                    from: route, localeIdentifier: localeIdentifier
                  ) else {
                return .noBicycleRoute
            }
            return .route(converted)
        case "unavailable" where decoded.reason == "no_bicycle_route" || decoded.reason == "request_too_long":
            return .noBicycleRoute
        default:
            return .unavailable(.serviceError, retryAfterSeconds: nil)
        }
    }
}
