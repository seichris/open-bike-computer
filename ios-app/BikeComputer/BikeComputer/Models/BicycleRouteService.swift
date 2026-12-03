import Foundation

/// A Valhalla bicycle preference offered by Create a Route.
nonisolated enum BicycleRouteProfileV1: String, CaseIterable, Codable, Sendable {
    case road
    case gravel
    case everyday
    case mountain

    var title: String {
        switch self {
        case .road: "Road"
        case .gravel: "Gravel"
        case .everyday: "Everyday"
        case .mountain: "Mountain"
        }
    }
}

/// How much of a route runs on each kind of surface, from the bicycle route
/// service's `surfaces` object. Metres that the map has no surface for are
/// `unknownMeters`.
nonisolated struct RouteSurfaceBreakdownV1: Codable, Equatable, Sendable {
    var pavedMeters: Double
    var gravelMeters: Double
    var unpavedMeters: Double
    var unknownMeters: Double

    static let zero = RouteSurfaceBreakdownV1(
        pavedMeters: 0, gravelMeters: 0, unpavedMeters: 0, unknownMeters: 0
    )

    var totalMeters: Double { pavedMeters + gravelMeters + unpavedMeters + unknownMeters }

    var isValid: Bool {
        [pavedMeters, gravelMeters, unpavedMeters, unknownMeters]
            .allSatisfy { $0.isFinite && $0 >= 0 }
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        RouteSurfaceBreakdownV1(
            pavedMeters: lhs.pavedMeters + rhs.pavedMeters,
            gravelMeters: lhs.gravelMeters + rhs.gravelMeters,
            unpavedMeters: lhs.unpavedMeters + rhs.unpavedMeters,
            unknownMeters: lhs.unknownMeters + rhs.unknownMeters
        )
    }
}

nonisolated enum RouteSurfaceKind: CaseIterable, Hashable, Sendable {
    case paved
    case gravel
    case unpaved
    case unknown

    var title: String {
        switch self {
        case .paved: "paved"
        case .gravel: "gravel"
        case .unpaved: "unpaved"
        case .unknown: "unknown"
        }
    }
}

nonisolated extension RouteSurfaceBreakdownV1 {
    /// Each surface's share of the route, largest known first and unknown
    /// last, leaving out surfaces the route never uses.
    var shares: [(kind: RouteSurfaceKind, fraction: Double)] {
        let total = totalMeters
        guard isValid, total > 0 else { return [] }
        let known: [(kind: RouteSurfaceKind, fraction: Double)] = [
            (.paved, pavedMeters / total),
            (.gravel, gravelMeters / total),
            (.unpaved, unpavedMeters / total)
        ].filter { $0.fraction > 0 }.sorted { $0.fraction > $1.fraction }
        let unknown = unknownMeters / total
        return unknown > 0 ? known + [(.unknown, unknown)] : known
    }

    /// "82% paved · 12% gravel · 6% unpaved"; a share under one percent
    /// reads "<1%".
    var summary: String {
        shares.map { share in
            let percent = (share.fraction * 100).rounded()
            let value = percent < 1 ? "<1%" : "\(Int(percent))%"
            return "\(value) \(share.kind.title)"
        }.joined(separator: " · ")
    }
}

/// A stretch of a bicycle route the rider does not ride: a walk with the
/// bike, or a ferry. From the `mode` of the bicycle route service's
/// maneuvers. Phone-only: it never enters the saved route archive.
nonisolated struct RouteStretchV1: Equatable, Sendable {
    nonisolated enum Kind: Equatable, Sendable {
        case walk
        case ferry
    }

    let kind: Kind
    let meters: Double
    /// The stretch's own points in travel order (WGS-84), for the map.
    let points: [RouteCoordinateV1]

    /// The stretches of a service route whose geometry `points` holds. Back
    /// to back maneuvers of one mode are one stretch. A walk shorter than
    /// the conversion's `minimumWalkNoticeMeters` is left out, like its
    /// notice; a ferry never is.
    static func stretches(
        in maneuvers: [BicycleDetourServiceResponseV1.Maneuver],
        points: [RouteCoordinateV1]
    ) -> [RouteStretchV1] {
        var stretches: [RouteStretchV1] = []
        var index = 0
        while index < maneuvers.count {
            let kind: Kind
            switch maneuvers[index].mode {
            case BicycleDetourServiceResponseV1.Maneuver.walkMode: kind = .walk
            case BicycleDetourServiceResponseV1.Maneuver.ferryMode: kind = .ferry
            default:
                index += 1
                continue
            }
            var end = index
            while end + 1 < maneuvers.count, maneuvers[end + 1].mode == maneuvers[index].mode {
                end += 1
            }
            let meters = maneuvers[index...end].reduce(0) { $0 + max($1.lengthMeters, 0) }
            let first = maneuvers[index].beginShapeIndex
            let last = maneuvers[end].endShapeIndex
            index = end + 1
            guard meters.isFinite, first >= 0, last < points.count, last > first,
                  kind == .ferry || meters >= BicycleDetourServiceConversionV1.minimumWalkNoticeMeters else {
                continue
            }
            stretches.append(RouteStretchV1(kind: kind, meters: meters, points: Array(points[first...last])))
        }
        return stretches
    }
}

/// The words for a route's walks and ferries: the sentence added to the
/// instruction where a walk begins, and the line under a plan's headline.
/// Lengths read in the rider's units, like the headline: metres and
/// kilometres, or feet and miles on an iPhone set to miles.
nonisolated enum RouteStretchFormat {
    static let metersPerMile = 1_609.344
    static let feetPerMeter = 3.280_839_895

    /// "200 m", "1.8 km", "650 ft" or "1.1 mi".
    static func length(
        _ meters: Double,
        usesMetricSystem: Bool = RouteClimbV1.riderUsesMetricSystem,
        locale: Locale = .current
    ) -> String {
        func number(_ value: Double, fractionDigits: Int = 0) -> String {
            value.formatted(.number.precision(.fractionLength(fractionDigits)).locale(locale))
        }
        if usesMetricSystem {
            // To the nearest 10 m, as a rider reads a short distance.
            return meters < 995
                ? "\(number((meters / 10).rounded() * 10)) m"
                : "\(number(meters / 1_000, fractionDigits: 1)) km"
        }
        let feet = meters * feetPerMeter
        return feet < 975
            ? "\(number((feet / 50).rounded() * 50)) ft"
            : "\(number(meters / metersPerMile, fractionDigits: 1)) mi"
    }

    /// "Walk your bike 200 m." Kept short: the bike computer shows 63 bytes
    /// of an instruction, and this follows the turn it belongs to.
    static func walkNotice(
        meters: Double,
        usesMetricSystem: Bool = RouteClimbV1.riderUsesMetricSystem,
        locale: Locale = .current
    ) -> String {
        "Walk your bike \(length(meters, usesMetricSystem: usesMetricSystem, locale: locale))."
    }

    /// Writes the notice for a leg asked in `localeIdentifier`, or nil when
    /// that language is not English. Valhalla writes its instructions in the
    /// request's language, and an English sentence inside a German one would
    /// reach spoken directions, the Watch and the bike computer. The map and
    /// the summary line mark the walk in every language.
    static func walkNoticeWriter(localeIdentifier: String) -> ((Double) -> String)? {
        let language = BicycleDetourServiceRequestV1.languageTag(localeIdentifier)
            .split(separator: "-").first?.lowercased()
        return language == "en" ? { walkNotice(meters: $0) } : nil
    }

    /// "Includes 400 m on foot and a 1.8 km ferry.", or nil for a route
    /// that is ridden all the way.
    static func summary(
        of stretches: [RouteStretchV1],
        usesMetricSystem: Bool = RouteClimbV1.riderUsesMetricSystem,
        locale: Locale = .current
    ) -> String? {
        let walked = stretches.filter { $0.kind == .walk }.reduce(0) { $0 + $1.meters }
        let ferries = stretches.filter { $0.kind == .ferry }
        let ferried = ferries.reduce(0) { $0 + $1.meters }
        var parts: [String] = []
        if walked > 0 {
            parts.append("\(length(walked, usesMetricSystem: usesMetricSystem, locale: locale)) on foot")
        }
        if ferries.count == 1 {
            parts.append("a \(length(ferried, usesMetricSystem: usesMetricSystem, locale: locale)) ferry")
        } else if ferries.count > 1 {
            parts.append(
                "\(ferries.count) ferries (\(length(ferried, usesMetricSystem: usesMetricSystem, locale: locale)))"
            )
        }
        return parts.isEmpty ? nil : "Includes \(parts.joined(separator: " and "))."
    }
}

/// One route the bicycle route service offered for a leg: its first answer
/// or one of the alternatives.
nonisolated struct BicycleRouteOptionV1: Equatable {
    let route: NavigationRouteV1
    let surfaces: RouteSurfaceBreakdownV1?
    /// The route's climb and descent, when the service's graph has heights.
    var climb: RouteClimbV1? = nil
    /// Where the rider walks or takes a ferry on this route.
    var stretches: [RouteStretchV1] = []
}

/// Wire contract of `POST /v1/bicycle-routes`: one leg between two points
/// with a bicycle profile (see docs/saved-route-detours.md).
nonisolated enum BicycleRouteServiceContractV1 {
    static let requestSchema = "bicino-bicycle-route-request-v1"
    static let responseSchema = "bicino-bicycle-route-response-v1"
    static let path = "/v1/bicycle-routes"
    static let maximumResponseBytes = 2 * 1_024 * 1_024
    static let minimumSeparationMeters = 10.0
    /// The service rejects longer legs; the app sends them to Apple Maps.
    static let maximumSeparationMeters = 150_000.0
    /// Alternatives asked for per leg, the most the service returns.
    static let maximumAlternatives = 2
}

nonisolated struct BicycleRouteServiceRequestV1: Codable, Equatable, Sendable {
    nonisolated struct Point: Codable, Equatable, Sendable {
        let latitudeE6: Int32
        let longitudeE6: Int32
    }

    let schema: String
    let requestId: String
    let origin: Point
    let destination: Point
    let profile: String
    let locale: String
    /// Sent only when asked for, so a plain request stays the original shape.
    let alternatives: Int?
    let surfaces: Bool?

    init(
        origin: RouteCoordinateV1,
        destination: RouteCoordinateV1,
        profile: BicycleRouteProfileV1,
        localeIdentifier: String,
        alternatives: Int = 0,
        surfaces: Bool = false,
        requestID: UUID = UUID()
    ) {
        schema = BicycleRouteServiceContractV1.requestSchema
        requestId = requestID.uuidString.lowercased()
        self.origin = Point(
            latitudeE6: BicycleDetourServiceRequestV1.microdegrees(origin.latitude),
            longitudeE6: BicycleDetourServiceRequestV1.microdegrees(origin.longitude)
        )
        self.destination = Point(
            latitudeE6: BicycleDetourServiceRequestV1.microdegrees(destination.latitude),
            longitudeE6: BicycleDetourServiceRequestV1.microdegrees(destination.longitude)
        )
        self.profile = profile.rawValue
        locale = BicycleDetourServiceRequestV1.languageTag(localeIdentifier)
        let alternatives = min(max(alternatives, 0), BicycleRouteServiceContractV1.maximumAlternatives)
        self.alternatives = alternatives > 0 ? alternatives : nil
        self.surfaces = surfaces ? true : nil
    }
}

/// Each route object has the detour route's shape plus the profile it used,
/// its surface breakdown when asked for, and its climb (`ascentMeters` and
/// `descentMeters`) when the service's graph is graded with elevation.
nonisolated struct BicycleRouteServiceResponseV1: Decodable, Equatable {
    /// One route object: the shared detour route shape and its extra fields.
    nonisolated struct Route: Decodable, Equatable {
        /// The profile is required; a malformed surface breakdown or climb
        /// is dropped rather than failing the route.
        nonisolated private struct Extras: Decodable {
            private enum CodingKeys: String, CodingKey {
                case profile, surfaces, ascentMeters, descentMeters
            }

            let profile: String
            let surfaces: RouteSurfaceBreakdownV1?
            let climb: RouteClimbV1?

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                profile = try container.decode(String.self, forKey: .profile)
                surfaces = try? container.decodeIfPresent(RouteSurfaceBreakdownV1.self, forKey: .surfaces)
                // The service sends both or neither; half a pair is no climb.
                if let ascent = try? container.decodeIfPresent(Double.self, forKey: .ascentMeters),
                   let descent = try? container.decodeIfPresent(Double.self, forKey: .descentMeters) {
                    climb = RouteClimbV1(ascentMeters: ascent, descentMeters: descent)
                } else {
                    climb = nil
                }
            }
        }

        let route: BicycleDetourServiceResponseV1.Route
        let profile: String
        let surfaces: RouteSurfaceBreakdownV1?
        let climb: RouteClimbV1?

        init(from decoder: Decoder) throws {
            route = try BicycleDetourServiceResponseV1.Route(from: decoder)
            let extras = try Extras(from: decoder)
            profile = extras.profile
            surfaces = extras.surfaces
            climb = extras.climb
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schema, status, route, alternatives, reason
    }

    let schema: String
    let status: String
    let route: Route?
    /// Undecodable alternatives are dropped; they never cost the main route.
    let alternatives: [Route]
    let reason: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(String.self, forKey: .schema)
        status = try container.decode(String.self, forKey: .status)
        route = try container.decodeIfPresent(Route.self, forKey: .route)
        alternatives = (try? container.decodeIfPresent([Lenient<Route>].self, forKey: .alternatives))?
            .compactMap(\.value) ?? []
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
    }

    /// Decodes one array element, or nothing when it does not decode.
    nonisolated private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) throws {
            value = try? Value(from: decoder)
        }
    }
}

/// One leg question. Coordinates are WGS-84; nothing else of the route
/// leaves the phone.
/// Credits for the elevation data a graded Bicino routing graph takes its hill
/// grades from. Ready route and detour answers carry them as
/// `elevationAttribution`, beside the OpenStreetMap provider attribution that
/// stays fixed. The last credits received are kept for Settings. An answer
/// without credits leaves them as they are: routes saved from a graded graph
/// still come from that data.
nonisolated enum BicycleRoutingElevationCreditsV1 {
    static let defaultsKey = "BicycleRoutingElevationCredits.v1"
    static let maximumLines = 16
    static let maximumLineLength = 600

    nonisolated private struct Answer: Decodable {
        let schema: String
        let status: String
        let elevationAttribution: [String]?
    }

    /// The credits of a ready route or detour answer, or nil when it carries
    /// none or they are malformed.
    static func credits(in response: BicycleDetourHTTPResponseV1) -> [String]? {
        guard response.statusCode == 200,
              let answer = try? JSONDecoder().decode(Answer.self, from: response.body),
              [BicycleRouteServiceContractV1.responseSchema, BicycleDetourServiceContractV1.responseSchema]
                .contains(answer.schema),
              answer.status == "ready",
              let lines = answer.elevationAttribution else {
            return nil
        }
        return isValid(lines) ? lines : nil
    }

    static func record(from response: BicycleDetourHTTPResponseV1, defaults: UserDefaults = .standard) {
        guard let lines = credits(in: response) else { return }
        defaults.set(lines, forKey: defaultsKey)
    }

    /// The credits Settings lists; empty until a graded graph answered.
    static func stored(defaults: UserDefaults = .standard) -> [String] {
        guard let lines = defaults.stringArray(forKey: defaultsKey), isValid(lines) else { return [] }
        return lines
    }

    private static func isValid(_ lines: [String]) -> Bool {
        (1...maximumLines).contains(lines.count) && lines.allSatisfy {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= maximumLineLength
        }
    }
}

nonisolated struct BicycleRouteQueryV1: Equatable, Sendable {
    let origin: RouteCoordinateV1
    let destination: RouteCoordinateV1
    let originLabel: String
    let destinationLabel: String
    let profile: BicycleRouteProfileV1
    let localeIdentifier: String
    /// Alternative routes to ask for, from 0 to the contract's maximum.
    var alternatives: Int = 0
    /// Whether to ask for each route's surface breakdown.
    var surfaces: Bool = false
}

/// What the bicycle route service answered for one leg.
nonisolated enum BicycleRouteServiceOutcomeV1: Equatable {
    /// The service's route first, then any usable alternatives.
    case routes([BicycleRouteOptionV1])
    /// No bicycle route between these points, which includes points outside
    /// the service's graph (where Apple Maps has cycling directions).
    case noBicycleRoute
    /// This server does not offer bicycle routes (not deployed or disabled).
    case notOffered
    case offline
    case busy(retryAfterSeconds: Int?)
    case failed
    case cancelled
}

nonisolated enum BicycleRouteServiceDecoderV1 {
    /// Validates the HTTP answer and maps it to a leg outcome.
    static func outcome(
        for response: BicycleDetourHTTPResponseV1,
        query: BicycleRouteQueryV1
    ) -> BicycleRouteServiceOutcomeV1 {
        switch response.statusCode {
        case 200:
            break
        case 404:
            return .notOffered
        case 429, 503:
            let retryAfter = response.retryAfter
                .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                .map { min(max($0, 1), 3_600) }
            return .busy(retryAfterSeconds: retryAfter)
        default:
            return .failed
        }
        let mediaType = (response.contentType ?? "").split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        guard response.cacheControl?.lowercased() == "private, no-store",
              mediaType == "application/json",
              response.body.count <= BicycleRouteServiceContractV1.maximumResponseBytes,
              let decoded = try? JSONDecoder().decode(BicycleRouteServiceResponseV1.self, from: response.body),
              decoded.schema == BicycleRouteServiceContractV1.responseSchema else {
            return .failed
        }
        switch decoded.status {
        case "ready":
            guard let route = decoded.route,
                  let first = option(from: route, query: query) else {
                return .failed
            }
            let alternatives = decoded.alternatives
                .prefix(query.alternatives)
                .compactMap { option(from: $0, query: query) }
            return .routes([first] + alternatives)
        case "unavailable" where decoded.reason == "no_bicycle_route" || decoded.reason == "request_too_long":
            return .noBicycleRoute
        case "unavailable" where decoded.reason == "service_disabled":
            return .notOffered
        default:
            return .failed
        }
    }

    /// A converted route for the asked profile; a malformed surface breakdown
    /// or climb is dropped rather than failing the route.
    private static func option(
        from route: BicycleRouteServiceResponseV1.Route,
        query: BicycleRouteQueryV1
    ) -> BicycleRouteOptionV1? {
        guard route.profile == query.profile.rawValue,
              let converted = try? BicycleDetourServiceConversionV1.route(
                  from: route.route,
                  sourceLabel: query.originLabel,
                  destinationLabel: query.destinationLabel,
                  localeIdentifier: query.localeIdentifier,
                  walkNotice: RouteStretchFormat.walkNoticeWriter(localeIdentifier: query.localeIdentifier)
              ) else {
            return nil
        }
        let surfaces = query.surfaces ? route.surfaces.flatMap { $0.isValid ? $0 : nil } : nil
        let climb = route.climb.flatMap { $0.isValid ? $0 : nil }
        return BicycleRouteOptionV1(
            route: converted,
            surfaces: surfaces,
            climb: climb,
            stretches: RouteStretchV1.stretches(in: route.route.maneuvers, points: converted.points)
        )
    }
}

/// Sends one request body to the Bicino service: the phone's authenticated
/// service session, or a test double.
@MainActor
protocol BicycleRouteServiceTransporting: AnyObject {
    func post(_ request: BicycleRouteServiceRequestV1) async throws -> BicycleDetourHTTPResponseV1
}

@MainActor
protocol BicycleRouteServicing: AnyObject {
    func route(for query: BicycleRouteQueryV1) async -> BicycleRouteServiceOutcomeV1
    func cancel()
}

/// The Bicino Valhalla bicycle route service for Create a Route legs. Only
/// the leg's two end points, the profile, the locale and the alternatives and
/// surfaces options are sent.
@MainActor
final class BicinoBicycleRouteService: BicycleRouteServicing {
    private let transport: BicycleRouteServiceTransporting
    private var generation: UInt64 = 0
    private(set) var lastRequest: BicycleRouteServiceRequestV1?

    init(transport: BicycleRouteServiceTransporting) {
        self.transport = transport
    }

    func route(for query: BicycleRouteQueryV1) async -> BicycleRouteServiceOutcomeV1 {
        generation &+= 1
        let current = generation
        let request = BicycleRouteServiceRequestV1(
            origin: query.origin,
            destination: query.destination,
            profile: query.profile,
            localeIdentifier: query.localeIdentifier,
            alternatives: query.alternatives,
            surfaces: query.surfaces
        )
        lastRequest = request
        do {
            let response = try await transport.post(request)
            guard current == generation, !Task.isCancelled else { return .cancelled }
            return BicycleRouteServiceDecoderV1.outcome(for: response, query: query)
        } catch is CancellationError {
            return .cancelled
        } catch let error as URLError {
            guard current == generation else { return .cancelled }
            switch error.code {
            case .cancelled:
                return .cancelled
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed,
                 .internationalRoamingOff, .cannotFindHost, .dnsLookupFailed,
                 .cannotConnectToHost, .timedOut:
                return .offline
            default:
                return .failed
            }
        } catch {
            // The installation credential or App Attest is unavailable here.
            guard current == generation else { return .cancelled }
            return .notOffered
        }
    }

    func cancel() {
        generation &+= 1
    }
}
