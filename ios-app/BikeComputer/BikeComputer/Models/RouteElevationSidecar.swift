import Foundation

/// Exact saved-route archive a sidecar belongs to. A sidecar for a deleted,
/// replaced or expired archive is never used and is pruned on reload.
nonisolated struct RouteElevationArchiveBindingV1: Codable, Equatable, Hashable, Sendable {
    let routeID: UUID
    let revision: UInt32
    let contentHash: String
}

/// The climb and the descent along a bike route in metres, as Bicino's bicycle
/// route service reads them from the heights its graph stores (`ascentMeters`
/// and `descentMeters` of a route answer). Create a Route adds them up over a
/// plan's legs. Apple Maps routes have none.
nonisolated struct RouteClimbV1: Codable, Equatable, Sendable {
    /// More than any route the app plans can climb; a larger figure is not one.
    static let maximumMeters = 100_000.0
    static let feetPerMeter = 3.280_839_895

    var ascentMeters: Double
    var descentMeters: Double

    static let zero = RouteClimbV1(ascentMeters: 0, descentMeters: 0)

    /// Whether the rider's iPhone is set to metres rather than miles and feet.
    static var riderUsesMetricSystem: Bool { Locale.current.measurementSystem == .metric }

    var isValid: Bool {
        [ascentMeters, descentMeters].allSatisfy { $0.isFinite && $0 >= 0 && $0 <= Self.maximumMeters }
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        RouteClimbV1(
            ascentMeters: lhs.ascentMeters + rhs.ascentMeters,
            descentMeters: lhs.descentMeters + rhs.descentMeters
        )
    }

    /// The climb of a plan whose legs each have one, or nil when a leg has
    /// none: part of a climb would read as the whole.
    static func total(of legs: [RouteClimbV1?]) -> RouteClimbV1? {
        guard !legs.isEmpty, !legs.contains(where: { $0 == nil }) else { return nil }
        let sum = legs.compactMap { $0 }.reduce(.zero, +)
        return sum.isValid ? sum : nil
    }

    /// "118 m climb", or "387 ft climb" for a rider who uses miles and feet.
    func climbText(
        usesMetricSystem: Bool = RouteClimbV1.riderUsesMetricSystem,
        locale: Locale = .current
    ) -> String {
        let value = usesMetricSystem ? ascentMeters : ascentMeters * Self.feetPerMeter
        let number = Int(value.rounded()).formatted(.number.locale(locale))
        return usesMetricSystem
            ? String(localized: "\(number) m climb")
            : String(localized: "\(number) ft climb")
    }
}

/// How a rider covers a stretch of a bike route that is not ridden.
nonisolated enum RouteStretchKindV1: String, Codable, Equatable, Sendable {
    case walk
    case ferry
}

/// A walked or ferry stretch of a saved Create a Route plan: its kind, its
/// length and the range of the saved route's points it covers. It holds no
/// coordinates and is kept in the route's sidecar, never in the archive.
nonisolated struct SavedRouteStretchV1: Codable, Equatable, Sendable {
    /// More than a saved route can hold; a longer stretch is not one.
    static let maximumMeters = 10_000_000.0
    static let maximumCount = 256

    let kind: RouteStretchKindV1
    let meters: Double
    let startIndex: Int
    let endIndex: Int

    /// Whether the stretch lies inside a route of `pointCount` points.
    func isValid(pointCount: Int) -> Bool {
        meters.isFinite && meters > 0 && meters <= Self.maximumMeters &&
            startIndex >= 0 && endIndex > startIndex && endIndex < pointCount
    }
}

/// The words for a route's walks and ferries: the sentence added to the
/// instruction where a walk begins, and the line under a plan's headline
/// and on a saved route's card.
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

    /// "Includes 400 m on foot and a 1.8 km ferry.", or nil for a route
    /// that is ridden all the way.
    static func summary(
        ofLengths lengths: [(kind: RouteStretchKindV1, meters: Double)],
        usesMetricSystem: Bool = RouteClimbV1.riderUsesMetricSystem,
        locale: Locale = .current
    ) -> String? {
        let walked = lengths.filter { $0.kind == .walk }.reduce(0) { $0 + $1.meters }
        let ferries = lengths.filter { $0.kind == .ferry }
        let ferried = ferries.reduce(0) { $0 + $1.meters }
        let foot = length(walked, usesMetricSystem: usesMetricSystem, locale: locale)
        let ferry = length(ferried, usesMetricSystem: usesMetricSystem, locale: locale)
        let ferryCount = ferries.count
        switch (walked > 0, ferryCount) {
        case (false, 0):
            return nil
        case (true, 0):
            return String(localized: "Includes \(foot) on foot.")
        case (true, 1):
            return String(localized: "Includes \(foot) on foot and a \(ferry) ferry.")
        case (true, _):
            return String(localized: "Includes \(foot) on foot and \(ferryCount) ferries (\(ferry)).")
        case (false, 1):
            return String(localized: "Includes a \(ferry) ferry.")
        case (false, _):
            return String(localized: "Includes \(ferryCount) ferries (\(ferry)).")
        }
    }
}

nonisolated extension RouteStretchFormat {
    /// The summary line of a saved route's stretches.
    static func summary(
        of stretches: [SavedRouteStretchV1],
        usesMetricSystem: Bool = RouteClimbV1.riderUsesMetricSystem,
        locale: Locale = .current
    ) -> String? {
        summary(
            ofLengths: stretches.map { ($0.kind, $0.meters) },
            usesMetricSystem: usesMetricSystem,
            locale: locale
        )
    }
}

/// Phone-only companion of a durable saved route. It keeps validated GPX
/// `<ele>` values (decimetres) and the last service profile so a saved route's
/// elevation works offline, and the climb and the walked and ferry stretches
/// a Create a Route plan was saved with. It holds no coordinates; Apple Maps
/// routes never receive one because their geometry is not sent to the
/// elevation service.
nonisolated struct RouteElevationSidecarV1: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maximumBytes = 2 * 1_024 * 1_024

    let schemaVersion: Int
    let binding: RouteElevationArchiveBindingV1
    let geometryDigest: String
    let gpxVertexElevationsDecimeters: [Int32?]?
    let serviceProfile: RouteElevationProfileV1?
    /// The climb Bicino's bicycle route service gave the saved plan. It
    /// belongs to the archive, not to a profile, so a new profile keeps it.
    /// Absent in sidecars written before the service answered a climb.
    let plannedClimb: RouteClimbV1?
    /// Where the saved plan is walked or crosses by ferry, as ranges of the
    /// archive's points. Like the climb it belongs to the archive. Absent in
    /// sidecars written before the service marked those maneuvers, and for
    /// a plan ridden all the way.
    let plannedStretches: [SavedRouteStretchV1]?

    init(
        binding: RouteElevationArchiveBindingV1,
        geometryDigest: String,
        gpxVertexElevations: [Double?]?,
        serviceProfile: RouteElevationProfileV1?,
        plannedClimb: RouteClimbV1? = nil,
        plannedStretches: [SavedRouteStretchV1]? = nil
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.binding = binding
        self.geometryDigest = geometryDigest
        gpxVertexElevationsDecimeters = gpxVertexElevations?.map { value in
            guard let value, value.isFinite, abs(value) <= 100_000 else { return nil }
            return Int32((value * 10).rounded(.toNearestOrAwayFromZero))
        }
        self.serviceProfile = serviceProfile
        self.plannedClimb = plannedClimb.flatMap { $0.isValid ? $0 : nil }
        self.plannedStretches = plannedStretches.flatMap { $0.isEmpty ? nil : Array($0.prefix(SavedRouteStretchV1.maximumCount)) }
    }

    var gpxVertexElevations: [Double?]? {
        gpxVertexElevationsDecimeters?.map { $0.map { Double($0) / 10 } }
    }

    func replacingServiceProfile(_ profile: RouteElevationProfileV1?) -> Self {
        Self(binding: binding, geometryDigest: geometryDigest,
             gpxVertexElevations: gpxVertexElevations, serviceProfile: profile,
             plannedClimb: plannedClimb, plannedStretches: plannedStretches)
    }

    func replacingPlannedClimb(_ climb: RouteClimbV1?) -> Self {
        Self(binding: binding, geometryDigest: geometryDigest,
             gpxVertexElevations: gpxVertexElevations, serviceProfile: serviceProfile,
             plannedClimb: climb, plannedStretches: plannedStretches)
    }

    func replacingPlannedStretches(_ stretches: [SavedRouteStretchV1]?) -> Self {
        Self(binding: binding, geometryDigest: geometryDigest,
             gpxVertexElevations: gpxVertexElevations, serviceProfile: serviceProfile,
             plannedClimb: plannedClimb, plannedStretches: stretches)
    }
}

nonisolated final class RouteElevationSidecarStoreV1 {
    let directory: URL
    private let fileManager: FileManager

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    private func fileURL(routeID: UUID) -> URL {
        directory.appendingPathComponent(routeID.uuidString.lowercased() + ".json")
    }

    func load(_ binding: RouteElevationArchiveBindingV1) -> RouteElevationSidecarV1? {
        let url = fileURL(routeID: binding.routeID)
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              size.intValue <= RouteElevationSidecarV1.maximumBytes,
              let data = try? Data(contentsOf: url),
              let sidecar = try? JSONDecoder().decode(RouteElevationSidecarV1.self, from: data),
              sidecar.schemaVersion == RouteElevationSidecarV1.currentSchemaVersion,
              sidecar.binding == binding else {
            return nil
        }
        return sidecar
    }

    func save(_ sidecar: RouteElevationSidecarV1) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(sidecar)
        guard data.count <= RouteElevationSidecarV1.maximumBytes else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var directoryValues = URLResourceValues()
        directoryValues.isExcludedFromBackup = true
        var mutableDirectory = directory
        try? mutableDirectory.setResourceValues(directoryValues)
        let destination = fileURL(routeID: sidecar.binding.routeID)
        try data.write(to: destination, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDestination = destination
        try? mutableDestination.setResourceValues(values)
#if os(iOS) || os(watchOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: destination.path
        )
#endif
    }

    func remove(routeID: UUID) {
        try? fileManager.removeItem(at: fileURL(routeID: routeID))
    }

    /// Removes sidecars whose archive is gone, replaced or expired.
    func prune(keeping bindings: Set<RouteElevationArchiveBindingV1>) {
        guard let files = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        let keep = Dictionary(bindings.map { ($0.routeID.uuidString.lowercased() + ".json", $0) },
                              uniquingKeysWith: { first, _ in first })
        for file in files where file.pathExtension == "json" {
            guard let binding = keep[file.lastPathComponent], load(binding) != nil else {
                try? fileManager.removeItem(at: file)
                continue
            }
        }
    }
}
