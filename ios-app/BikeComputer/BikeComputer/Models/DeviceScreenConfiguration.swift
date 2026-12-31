import CoreGraphics
import Foundation
import Security

typealias ConfiguredDeviceScreenType = RideBLEScreenTypeV1

extension RideBLEScreenTypeV1: Identifiable {
    var id: UInt8 { rawValue }
    var bit: UInt32 { 1 << UInt32(rawValue) }

    var title: String {
        switch self {
        case .map: return "Map"
        case .navigation: return "Navigation"
        case .rideStats: return "Ride Stats"
        case .mapPlusNavigation: return "Map + Navigation"
        case .batteryStatus: return "Battery Status"
        case .worldRadio: return "World Radio"
        case .elevation: return "Elevation"
        case .speed: return "Speed"
        case .powerCadence: return "Power & Cadence"
        case .clock: return "Clock"
        case .music: return "Music"
        case .nearby: return "Nearby"
        }
    }

    /// The screen type's name in the app's language. `title` stays English
    /// because it becomes the default screen name stored on the Bicino.
    var displayTitle: String {
        switch self {
        case .map: return String(localized: "Map")
        case .navigation: return String(localized: "Navigation")
        case .rideStats: return String(localized: "Ride Stats")
        case .mapPlusNavigation: return String(localized: "Map + Navigation")
        case .batteryStatus: return String(localized: "Battery Status")
        case .worldRadio: return String(localized: "World Radio")
        case .elevation: return String(localized: "Elevation")
        case .speed: return String(localized: "Speed")
        case .powerCadence: return String(localized: "Power & Cadence")
        case .clock: return String(localized: "Clock")
        case .music: return String(localized: "Music")
        case .nearby: return String(localized: "Nearby")
        }
    }

    /// World Radio keeps its wire value so installed firmware and stored
    /// documents still decode, but the app no longer shows, adds or plays it.
    var isRetiredFromApp: Bool { self == .worldRadio }
}

typealias RideStatsWidget = RideBLERideStatsWidgetV1

extension RideBLERideStatsWidgetV1: Identifiable {
    var id: UInt8 { rawValue }
    var bit: UInt32 { 1 << UInt32(rawValue) }

    var title: String {
        switch self {
        case .empty: return String(localized: "Empty")
        case .speed: return String(localized: "Speed")
        case .heartRate: return String(localized: "Heart Rate")
        case .heartRateZone: return String(localized: "Heart-Rate Zone")
        case .distance: return String(localized: "Distance")
        case .movingTime: return String(localized: "Moving Time")
        case .elapsedTime: return String(localized: "Elapsed Time")
        case .altitude: return String(localized: "Altitude")
        case .routeRemaining: return String(localized: "Route Remaining")
        case .power: return String(localized: "Power")
        case .cadence: return String(localized: "Cadence")
        case .averageSpeed: return String(localized: "Average Speed")
        case .maximumSpeed: return String(localized: "Maximum Speed")
        case .calories: return String(localized: "Calories")
        case .averageHeartRate: return String(localized: "Average Heart Rate")
        case .smartMetric1: return String(localized: "Smart Metric 1")
        case .smartMetric2: return String(localized: "Smart Metric 2")
        case .powerZone: return String(localized: "Power Zone")
        case .heartRateZoneTime: return String(localized: "Time in Current HR Zone")
        case .powerZoneTime: return String(localized: "Time in Current Power Zone")
        case .heartRateZoneRange: return String(localized: "Current HR Zone Range")
        case .powerZoneRange: return String(localized: "Current Power Zone Range")
        }
    }
}

struct DeviceScreenConfigurationCapabilities: Equatable, Sendable {
    static let valueByteCount = 14

    var schemaVersion: UInt8
    var maximumInstances: UInt8
    var maximumNameBytes: UInt8
    var rideStatsSlotCount: UInt8
    var supportedScreenTypes: UInt32
    var supportedRideStatsWidgets: UInt32
    var maximumDocumentBytes: UInt16
    /// CAP2 extended bit 10, not part of the screen TLV: the Bicino reads the
    /// Map + Navigation street-name byte. Without it the app sends the 19-byte
    /// Map + Navigation profile, which such firmware requires.
    var supportsMapNavigationStreetName = false
    /// CAP2 extended bit 11: the Bicino reads the Map + Navigation turn panel
    /// size after the street-name byte. Without it the app leaves the size out.
    var supportsMapNavigationGuidanceSize = false
    /// CAP2 extended bit 15 allows the per-screen opt-out in SCV1.
    var supportsMap3DDetails = false

    static let v1: DeviceScreenConfigurationCapabilities = {
        var capabilities = DeviceScreenConfigurationCapabilities(
            schemaVersion: RideBLEGeneratedProtocolV1.screenConfigurationSchemaVersion,
            maximumInstances: UInt8(RideBLEGeneratedProtocolV1.maximumScreenConfigurationInstances),
            maximumNameBytes: UInt8(RideBLEGeneratedProtocolV1.maximumScreenConfigurationNameBytes),
            rideStatsSlotCount: UInt8(RideBLEGeneratedProtocolV1.rideStatsConfigurationSlotCount),
            supportedScreenTypes: ConfiguredDeviceScreenType.allCases.reduce(0) { $0 | $1.bit },
            supportedRideStatsWidgets: RideStatsWidget.allCases.reduce(0) { $0 | $1.bit },
            maximumDocumentBytes: UInt16(RideBLEGeneratedProtocolV1.maximumScreenConfigurationDocumentBytes)
        )
        capabilities.supportsMapNavigationStreetName = true
        capabilities.supportsMapNavigationGuidanceSize = true
        capabilities.supportsMap3DDetails = true
        return capabilities
    }()

    func supports(_ type: ConfiguredDeviceScreenType) -> Bool {
        supportedScreenTypes & type.bit != 0
    }

    /// Supported, non-retired types available in the screen list.
    var addableScreenTypes: [ConfiguredDeviceScreenType] {
        ConfiguredDeviceScreenType.allCases.filter { supports($0) && !$0.isRetiredFromApp }
    }

    func supports(_ widget: RideStatsWidget) -> Bool {
        supportedRideStatsWidgets & widget.bit != 0
    }

    init?(tlvValue: Data) {
        guard tlvValue.count == Self.valueByteCount else { return nil }
        schemaVersion = tlvValue[0]
        maximumInstances = tlvValue[1]
        maximumNameBytes = tlvValue[2]
        rideStatsSlotCount = tlvValue[3]
        supportedScreenTypes = tlvValue.wireUInt32LE(at: 4)
        supportedRideStatsWidgets = tlvValue.wireUInt32LE(at: 8)
        maximumDocumentBytes = tlvValue.wireUInt16LE(at: 12)
        guard schemaVersion == RideBLEGeneratedProtocolV1.screenConfigurationSchemaVersion,
              maximumInstances > 0,
              maximumInstances <= RideBLEGeneratedProtocolV1.maximumScreenConfigurationInstances,
              maximumNameBytes > 0,
              maximumNameBytes <= RideBLEGeneratedProtocolV1.maximumScreenConfigurationNameBytes,
              rideStatsSlotCount == RideBLEGeneratedProtocolV1.rideStatsConfigurationSlotCount,
              maximumDocumentBytes > 0,
              maximumDocumentBytes <= RideBLEGeneratedProtocolV1.maximumScreenConfigurationDocumentBytes else {
            return nil
        }
    }

    init(
        schemaVersion: UInt8,
        maximumInstances: UInt8,
        maximumNameBytes: UInt8,
        rideStatsSlotCount: UInt8,
        supportedScreenTypes: UInt32,
        supportedRideStatsWidgets: UInt32,
        maximumDocumentBytes: UInt16
    ) {
        self.schemaVersion = schemaVersion
        self.maximumInstances = maximumInstances
        self.maximumNameBytes = maximumNameBytes
        self.rideStatsSlotCount = rideStatsSlotCount
        self.supportedScreenTypes = supportedScreenTypes
        self.supportedRideStatsWidgets = supportedRideStatsWidgets
        self.maximumDocumentBytes = maximumDocumentBytes
    }
}

struct DeviceScreenMapProfile: Equatable, Codable, Sendable {
    static let defaultRouteLineWidth: UInt8 = 15
    static let defaultVisibilityMask: UInt32 = 0x0fff
    static let roadVisibilityMask: UInt32 = (1 << 2) | (1 << 3) | (1 << 4) | (1 << 10) | (1 << 11)
    static let contoursVisibilityMask: UInt32 = 1 << 13
    static let poiVisibilityMask: UInt32 = 0x1f << 18
    static let terrainVisibilityMask: UInt32 = 0x3c000
    static let terrain3DVisibilityMask: UInt32 = 1 << 17
    /// Map + Navigation turn panel sizes: 6 is the largest.
    static let guidanceSizes: ClosedRange<UInt8> = 1...6
    /// Size 5 by default, also for a profile read without the size: at size 6
    /// the panel with the street name covers part of the rider's moving arrow.
    static let defaultGuidanceSize: UInt8 = 5
    // A clear bit keeps existing Map and Map + Navigation profiles enabled.
    static let disable3DMapDetailsMask: UInt32 = 1 << 23
    static let allowedVisibilityMask: UInt32 =
        defaultVisibilityMask | contoursVisibilityMask | terrainVisibilityMask | poiVisibilityMask |
        disable3DMapDetailsMask

    var minimumPolygonSize: UInt8 = 0
    var detailLevel: UInt8 = 2
    var routeLineWidth: UInt8 = 4
    var streetLineWidth: UInt8 = 4
    var positionMarkerScale: UInt8 = 2
    var zoomLevel: UInt8 = 3
    var visibilityMask: UInt32 = defaultVisibilityMask
    var labelDensity: UInt8 = 2
    var labelLanguageMode: UInt8 = 2
    var labelTextSize: UInt8 = 0
    var labelOrientation: UInt8 = 1
    var rotationMode: UInt8 = 0
    var birdsEyeEnabled = true
    var birdsEyePerspective: UInt8 = 1
    var buildings3DEnabled = true
    /// Map + Navigation only: the street of the next turn above the arrow.
    var streetNameShown = true
    /// Map + Navigation only: the size of the turn panel (the black area with
    /// the arrow, the distance and the street), 1 to 6.
    var guidanceSize: UInt8 = defaultGuidanceSize

    static var mapDefault: DeviceScreenMapProfile {
        var profile = DeviceScreenMapProfile()
        profile.routeLineWidth = defaultRouteLineWidth
        profile.visibilityMask |= poiVisibilityMask
        return profile
    }

    static var nearbyDefault: DeviceScreenMapProfile { .init() }

    func supported(by capabilities: DeviceScreenConfigurationCapabilities) -> Self {
        var profile = self
        if !capabilities.supportsMap3DDetails {
            profile.shows3DMapDetails = true
        }
        if !capabilities.supports(.nearby) {
            profile.visibilityMask &= ~Self.poiVisibilityMask
        }
        return profile
    }

    static var mapPlusNavigationDefault: DeviceScreenMapProfile {
        var profile = DeviceScreenMapProfile()
        profile.detailLevel = 0
        profile.routeLineWidth = defaultRouteLineWidth
        profile.zoomLevel = 2
        profile.visibilityMask = 0x0339
        profile.labelDensity = 0
        profile.rotationMode = 1
        return profile
    }

    var shows3DMapDetails: Bool {
        get { visibilityMask & Self.disable3DMapDetailsMask == 0 }
        set {
            if newValue { visibilityMask &= ~Self.disable3DMapDetailsMask }
            else { visibilityMask |= Self.disable3DMapDetailsMask }
        }
    }

    var shows3DTerrain: Bool {
        get { visibilityMask & Self.terrain3DVisibilityMask != 0 }
        set {
            visibilityMask &= ~Self.terrainVisibilityMask
            if newValue { visibilityMask |= Self.terrain3DVisibilityMask }
        }
    }

    func isValid(for type: ConfiguredDeviceScreenType) -> Bool {
        guard minimumPolygonSize <= 50,
              detailLevel <= 2,
              (2...48).contains(routeLineWidth),
              (1...24).contains(streetLineWidth),
              (1...5).contains(positionMarkerScale),
              zoomLevel <= 5,
              visibilityMask & ~Self.allowedVisibilityMask == 0,
              labelDensity <= 3,
              labelLanguageMode <= 2,
              labelTextSize <= 2,
              labelOrientation <= 1 else { return false }
        switch type {
        case .map: return rotationMode <= 1
        case .nearby:
            return shows3DMapDetails && visibilityMask & Self.terrainVisibilityMask == 0 && rotationMode <= 1
        case .mapPlusNavigation:
            return visibilityMask & (Self.terrainVisibilityMask & ~Self.terrain3DVisibilityMask) == 0 &&
                birdsEyePerspective <= 4 && rotationMode <= 1 &&
                Self.guidanceSizes.contains(guidanceSize)
        default: return false
        }
    }
}

struct RideStatsLayout: Equatable, Codable, Sendable {
    static let slotCount = 7
    static let defaultSlots: [RideStatsWidget] = [
        .speed, .heartRate, .heartRateZone, .distance,
        .movingTime, .smartMetric1, .smartMetric2,
    ]

    var slots: [RideStatsWidget] = defaultSlots
}

struct DeviceScreenInstance: Identifiable, Equatable, Codable, Sendable {
    var id: UInt32
    var type: ConfiguredDeviceScreenType
    var enabled: Bool
    var name: String
    var mapProfile: DeviceScreenMapProfile?
    var rideStatsLayout: RideStatsLayout?

    static func defaults(
        id: UInt32,
        type: ConfiguredDeviceScreenType,
        name: String? = nil
    ) -> DeviceScreenInstance {
        DeviceScreenInstance(
            id: id,
            type: type,
            enabled: true,
            name: name ?? type.title,
            mapProfile: type == .map ? .mapDefault :
                (type == .nearby ? .nearbyDefault :
                    (type == .mapPlusNavigation ? .mapPlusNavigationDefault : nil)),
            rideStatsLayout: type == .rideStats ? RideStatsLayout() : nil
        )
    }
}

enum DeviceScreenConfigurationValidationError: Error, Equatable, CustomStringConvertible {
    case unsupportedSchema
    case invalidInstanceCount
    case invalidID
    case duplicateID
    case invalidName
    case unsupportedType
    case invalidPayload
    case unsupportedWidget
    case emptyRideStatsLayout
    case allDisabled
    case invalidDefault
    case documentTooLarge

    var description: String {
        switch self {
        case .unsupportedSchema: return String(localized: "The device uses an unsupported screen-settings version.")
        case .invalidInstanceCount: return String(localized: "Add between 1 and 16 screens.")
        case .invalidID, .duplicateID: return String(localized: "A screen has an invalid identity.")
        case .invalidName: return String(localized: "Screen names must contain 1–24 UTF-8 bytes and no control characters.")
        case .unsupportedType: return String(localized: "A screen type is not supported by this device.")
        case .invalidPayload: return String(localized: "A screen contains invalid settings.")
        case .unsupportedWidget: return String(localized: "A workout widget is not supported by this device.")
        case .emptyRideStatsLayout: return String(localized: "A Ride Stats screen must show at least one widget.")
        case .allDisabled: return String(localized: "At least one screen must be enabled.")
        case .invalidDefault: return String(localized: "The default screen must be enabled.")
        case .documentTooLarge: return String(localized: "The screen configuration is too large.")
        }
    }
}

struct DeviceScreenConfigurationDocument: Equatable, Codable, Sendable {
    static let schemaVersion: UInt8 = 1
    var defaultInstanceID: UInt32
    var instances: [DeviceScreenInstance]

    static let legacyDefault = DeviceScreenConfigurationDocument(
        defaultInstanceID: 4,
        instances: [
            .defaults(id: 4, type: .mapPlusNavigation),
            .defaults(id: 3, type: .rideStats),
            .defaults(id: 1, type: .map),
            .defaults(id: 2, type: .navigation),
            .defaults(id: 5, type: .batteryStatus),
        ]
    )

    func validate(
        capabilities: DeviceScreenConfigurationCapabilities = .v1,
        encodedByteCount: Int? = nil
    ) throws {
        guard capabilities.schemaVersion == Self.schemaVersion else {
            throw DeviceScreenConfigurationValidationError.unsupportedSchema
        }
        guard !instances.isEmpty,
              instances.count <= Int(capabilities.maximumInstances) else {
            throw DeviceScreenConfigurationValidationError.invalidInstanceCount
        }
        var ids = Set<UInt32>()
        var hasEnabled = false
        var defaultEnabled = false
        for instance in instances {
            guard instance.id != 0 else {
                throw DeviceScreenConfigurationValidationError.invalidID
            }
            guard ids.insert(instance.id).inserted else {
                throw DeviceScreenConfigurationValidationError.duplicateID
            }
            let nameBytes = instance.name.data(using: .utf8) ?? Data()
            guard !nameBytes.isEmpty,
                  nameBytes.count <= Int(capabilities.maximumNameBytes),
                  !instance.name.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0)
                  }) else {
                throw DeviceScreenConfigurationValidationError.invalidName
            }
            guard capabilities.supports(instance.type) else {
                throw DeviceScreenConfigurationValidationError.unsupportedType
            }
            switch instance.type {
            case .map, .mapPlusNavigation, .nearby:
                guard let profile = instance.mapProfile,
                      profile.isValid(for: instance.type),
                      (profile.shows3DMapDetails || capabilities.supportsMap3DDetails),
                      (profile.visibilityMask & DeviceScreenMapProfile.poiVisibilityMask == 0 ||
                       capabilities.supports(.nearby)),
                      instance.rideStatsLayout == nil else {
                    throw DeviceScreenConfigurationValidationError.invalidPayload
                }
            case .rideStats:
                guard instance.mapProfile == nil,
                      let layout = instance.rideStatsLayout,
                      layout.slots.count == Int(capabilities.rideStatsSlotCount) else {
                    throw DeviceScreenConfigurationValidationError.invalidPayload
                }
                guard layout.slots.allSatisfy(capabilities.supports) else {
                    throw DeviceScreenConfigurationValidationError.unsupportedWidget
                }
                guard layout.slots.contains(where: { $0 != .empty }) else {
                    throw DeviceScreenConfigurationValidationError.emptyRideStatsLayout
                }
            case .navigation, .batteryStatus, .worldRadio, .elevation, .speed, .powerCadence, .clock, .music:
                guard instance.mapProfile == nil,
                      instance.rideStatsLayout == nil else {
                    throw DeviceScreenConfigurationValidationError.invalidPayload
                }
            }
            hasEnabled = hasEnabled || instance.enabled
            defaultEnabled = defaultEnabled ||
                (instance.enabled && instance.id == defaultInstanceID)
        }
        guard hasEnabled else {
            throw DeviceScreenConfigurationValidationError.allDisabled
        }
        guard defaultEnabled else {
            throw DeviceScreenConfigurationValidationError.invalidDefault
        }
        if let encodedByteCount,
           encodedByteCount > Int(capabilities.maximumDocumentBytes) {
            throw DeviceScreenConfigurationValidationError.documentTooLarge
        }
    }

    /// The document the app edits: retired screens removed, every other
    /// screen kept with its settings, order and enabled state. A default on
    /// a removed screen moves to the first enabled screen. If nothing enabled
    /// remains, the first remaining screen is turned on, or, when the device
    /// held only retired screens, the supported legacy screens are restored.
    func retiringAppRemovedScreens(
        capabilities: DeviceScreenConfigurationCapabilities = .v1
    ) -> DeviceScreenConfigurationDocument {
        guard instances.contains(where: { $0.type.isRetiredFromApp }) else { return self }
        var document = self
        document.instances.removeAll { $0.type.isRetiredFromApp }
        if document.instances.isEmpty {
            document.defaultInstanceID = Self.legacyDefault.defaultInstanceID
            let legacy = Self.legacyDefault.instances.filter { capabilities.supports($0.type) }
            let alternatives = capabilities.addableScreenTypes
                .filter { type in !legacy.contains { $0.type == type } }
                .map { DeviceScreenInstance.defaults(id: UInt32($0.rawValue) + 1, type: $0) }
            for var instance in legacy + alternatives {
                if !document.instances.isEmpty, !legacy.contains(where: { $0.type == instance.type }) {
                    break
                }
                instance.name = String(instance.name.prefix(Int(capabilities.maximumNameBytes)))
                instance.mapProfile = instance.mapProfile?.supported(by: capabilities)
                var candidate = document
                candidate.instances.append(instance)
                candidate.normalizeDefault()
                if (try? DeviceScreenConfigurationCodec.encode(candidate, capabilities: capabilities)) != nil {
                    document = candidate
                }
            }
        }
        if !document.instances.contains(where: \.enabled), !document.instances.isEmpty {
            document.instances[0].enabled = true
        }
        document.normalizeDefault()
        return document
    }

    mutating func normalizeDefault() {
        if !instances.contains(where: { $0.enabled && $0.id == defaultInstanceID }),
           let fallback = instances.first(where: \.enabled) {
            defaultInstanceID = fallback.id
        }
    }

    // Older editors stored a separate startup screen. Rotate their cycle so
    // it starts there while preserving which screen follows each other screen.
    mutating func rotateToStoredDefault() {
        guard instances.first(where: \.enabled)?.id != defaultInstanceID,
              let start = instances.firstIndex(where: { $0.id == defaultInstanceID }) else { return }
        instances = Array(instances[start...] + instances[..<start])
    }

    mutating func useFirstEnabledAsDefault() {
        if let first = instances.first(where: \.enabled) {
            defaultInstanceID = first.id
        }
    }

    mutating func setEnabled(_ enabled: Bool, instanceID: UInt32) -> Bool {
        guard let index = instances.firstIndex(where: { $0.id == instanceID }) else {
            return false
        }
        if !enabled && instances.filter(\.enabled).count == 1 && instances[index].enabled {
            return false
        }
        instances[index].enabled = enabled
        normalizeDefault()
        return true
    }

    mutating func remove(instanceID: UInt32) -> Bool {
        guard instances.count > 1,
              let index = instances.firstIndex(where: { $0.id == instanceID }) else {
            return false
        }
        let wasOnlyEnabled = instances[index].enabled && instances.filter(\.enabled).count == 1
        guard !wasOnlyEnabled else { return false }
        instances.remove(at: index)
        normalizeDefault()
        return true
    }

    mutating func move(fromOffsets: IndexSet, toOffset: Int) {
        let moving = fromOffsets.sorted().map { instances[$0] }
        for offset in fromOffsets.sorted(by: >) { instances.remove(at: offset) }
        let removedBefore = fromOffsets.filter { $0 < toOffset }.count
        instances.insert(contentsOf: moving, at: max(0, min(instances.count, toOffset - removedBefore)))
    }

    mutating func add(
        type: ConfiguredDeviceScreenType,
        after instanceID: UInt32?,
        generator: DeviceScreenInstanceIDGenerator = .secure
    ) throws -> UInt32 {
        let id = try generator.generate(excluding: Set(instances.map(\.id)))
        let duplicateNumber = instances.filter { $0.type == type }.count + 1
        let name = duplicateNumber == 1 ? type.title : "\(type.title) \(duplicateNumber)"
        let instance = DeviceScreenInstance.defaults(id: id, type: type, name: name)
        let insertionIndex = instanceID.flatMap { selected in
            instances.firstIndex(where: { $0.id == selected }).map { $0 + 1 }
        } ?? instances.endIndex
        instances.insert(instance, at: insertionIndex)
        return id
    }
}

/// Missing types are off in Settings. Reading the catalog must not change the
/// device, consume slots, or recreate a Music screen the rider removed.
struct DeviceScreenCatalog: Equatable {
    let source: DeviceScreenConfigurationDocument
    let rows: [DeviceScreenInstance]
    let limit: Int
    private let terrain: Bool
    private let navigationTerrain: Bool

    /// `order` lists the row IDs as last shown. The device stores no position
    /// for a preview, so only this keeps one between two stored screens.
    init(_ document: DeviceScreenConfigurationDocument,
         capabilities: DeviceScreenConfigurationCapabilities,
         terrain: Bool, navigationTerrain: Bool, order: [UInt32] = []) {
        source = document
        self.terrain = terrain
        self.navigationTerrain = navigationTerrain
        limit = Int(capabilities.maximumInstances)
        var screens = document.instances
        func offer(_ type: ConfiguredDeviceScreenType, terrainPreset: Bool = false) {
            let hasPreset = (type == .map && terrain) || (type == .mapPlusNavigation && navigationTerrain)
            guard capabilities.supports(type), !screens.contains(where: {
                $0.type == type && (!hasPreset || ($0.mapProfile?.shows3DTerrain == true) == terrainPreset)
            }) else { return }
            // Stable preview identities in the app namespace. Never alias a
            // stored instance, including duplicates with user-defined names.
            var id = 0x8000_0000 | UInt32(type.rawValue) | (terrainPreset ? 0x100 : 0)
            while screens.contains(where: { $0.id == id }) { id += 0x200 }
            var screen = DeviceScreenInstance.defaults(id: id, type: type)
            screen.enabled = false
            if terrainPreset {
                screen.name = type == .map ? "3D Terrain" : "3D Terrain + Navigation"
                screen.mapProfile?.visibilityMask &= ~(DeviceScreenMapProfile.poiVisibilityMask |
                    DeviceScreenMapProfile.roadVisibilityMask | DeviceScreenMapProfile.contoursVisibilityMask)
                screen.mapProfile?.shows3DTerrain = true
                screen.mapProfile?.labelDensity = 0
            }
            screen.name = String(screen.name.prefix(Int(capabilities.maximumNameBytes)))
            screen.mapProfile = screen.mapProfile?.supported(by: capabilities)
            screens.append(screen)
        }
        for type in capabilities.addableScreenTypes { offer(type) }
        if terrain { offer(.map, terrainPreset: true) }
        if navigationTerrain { offer(.mapPlusNavigation, terrainPreset: true) }
        rows = Self.arrange(stored: document.instances,
                            previews: Array(screens.dropFirst(document.instances.count)), order: order)
    }

    /// The same rows for a newer document, in the order shown here.
    func updated(for document: DeviceScreenConfigurationDocument,
                 capabilities: DeviceScreenConfigurationCapabilities) -> Self {
        Self(document, capabilities: capabilities, terrain: terrain,
             navigationTerrain: navigationTerrain, order: rows.map(\.id))
    }

    func isStored(_ id: UInt32) -> Bool {
        source.instances.contains { $0.id == id }
    }

    /// A preview needs a free slot before the rider can change or move it.
    func isAvailable(_ id: UInt32) -> Bool {
        isStored(id) || (source.instances.count < limit && rows.contains { $0.id == id })
    }

    func reordered(_ id: UInt32, to index: Int) -> [DeviceScreenInstance]? {
        guard rows.indices.contains(index),
              let start = rows.firstIndex(where: { $0.id == id }) else { return nil }
        var ordered = rows
        ordered.insert(ordered.remove(at: start), at: index)
        return ordered
    }

    /// The document after a move. The screen itself is stored, even while it
    /// is off, because the rider chose its place. Previews it passes are not.
    func moving(_ id: UInt32, to index: Int) -> DeviceScreenConfigurationDocument? {
        guard isAvailable(id), rows.firstIndex(where: { $0.id == id }) != index,
              let ordered = reordered(id, to: index) else { return nil }
        return document(storing: id, in: ordered)
    }

    /// The document after a preview's first edit, at its displayed place.
    func inserting(_ screen: DeviceScreenInstance) -> DeviceScreenConfigurationDocument? {
        guard !isStored(screen.id), isAvailable(screen.id),
              let index = rows.firstIndex(where: { $0.id == screen.id && $0.type == screen.type }) else {
            return nil
        }
        var edited = rows
        edited[index] = screen
        return document(storing: screen.id, in: edited)
    }

    private func document(storing id: UInt32,
                          in ordered: [DeviceScreenInstance]) -> DeviceScreenConfigurationDocument {
        var result = source
        result.instances = ordered.filter { isStored($0.id) || $0.id == id }
        result.useFirstEnabledAsDefault()
        return result
    }

    /// Stored screens always follow the document. A preview stays below the
    /// rows it was last shown below. New previews go to the end.
    private static func arrange(stored: [DeviceScreenInstance], previews: [DeviceScreenInstance],
                                order: [UInt32]) -> [DeviceScreenInstance] {
        var rows = stored
        for (place, id) in order.enumerated() {
            guard let preview = previews.first(where: { $0.id == id }) else { continue }
            let previous = rows.lastIndex { row in order[..<place].contains(row.id) }
            var index = previous.map { $0 + 1 } ?? 0
            while index < rows.count, !order.contains(rows[index].id) { index += 1 }
            rows.insert(preview, at: index)
        }
        return rows + previews.filter { !order.contains($0.id) }
    }
}

/// Where the screen rows and their switches were last laid out.
struct DeviceScreenRowGeometry {
    var frames: [UInt32: CGRect] = [:]
    var switches: [UInt32: CGRect] = [:]

    /// The row a hold at this point picks up. Switches and rows without a free
    /// slot are left alone.
    func holdableRow(at point: CGPoint, in catalog: DeviceScreenCatalog) -> UInt32? {
        guard let id = row(at: point, in: catalog), catalog.isAvailable(id),
              let toggle = switches[id],
              !toggle.insetBy(dx: -4, dy: 0).contains(point) else { return nil }
        return id
    }

    /// The finger can drift before the hold is recognized. It still picks up
    /// the row it touched first, unless it is now on a switch or on a row that
    /// can't be moved.
    func canHold(_ id: UInt32, at point: CGPoint, in catalog: DeviceScreenCatalog) -> Bool {
        catalog.isAvailable(id) &&
            (row(at: point, in: catalog) == nil || holdableRow(at: point, in: catalog) != nil)
    }

    /// The slot for a held row after the finger moved this far: the one whose
    /// center is nearest to where the row's own center would now be.
    ///
    /// The slots depend on row heights only, never on the rows as they move on
    /// screen. One finger position therefore always gives one slot, and a short
    /// row can't trade places with a taller one again and again.
    func slot(holding id: UInt32, movedBy translation: CGSize, in catalog: DeviceScreenCatalog,
              columns: Int, spacing: CGFloat) -> Int? {
        guard columns > 0, let held = frames[id]?.size,
              let start = catalog.rows.firstIndex(where: { $0.id == id }) else { return nil }
        // A row that was never on screen has no height yet.
        let measured = catalog.rows.compactMap { frames[$0.id]?.height }
        let estimate = measured.reduce(0, +) / CGFloat(measured.count)
        var others = catalog.rows.map { frames[$0.id]?.height ?? estimate }
        others.remove(at: start)
        let centers = (0...others.count).map { slot -> CGPoint in
            var heights = others
            heights.insert(held.height, at: slot)
            let top = (0..<(slot / columns)).reduce(CGFloat.zero) { top, line in
                top + (heights[(line * columns)..<((line + 1) * columns)].max() ?? 0) + spacing
            }
            return CGPoint(x: CGFloat(slot % columns) * (held.width + spacing), y: top + held.height / 2)
        }
        func distance(_ center: CGPoint) -> CGFloat {
            let x = centers[start].x + translation.width - center.x
            let y = centers[start].y + translation.height - center.y
            return x * x + y * y
        }
        return centers.indices.min { distance(centers[$0]) < distance(centers[$1]) }
    }

    private func row(at point: CGPoint, in catalog: DeviceScreenCatalog) -> UInt32? {
        catalog.rows.first { frames[$0.id]?.contains(point) == true }?.id
    }
}

struct DeviceScreenInstanceIDGenerator: Sendable {
    enum GenerationError: Error { case entropyUnavailable }
    var randomValue: @Sendable () throws -> UInt32

    static let secure = DeviceScreenInstanceIDGenerator {
        var value: UInt32 = 0
        guard SecRandomCopyBytes(kSecRandomDefault, MemoryLayout.size(ofValue: value), &value) == errSecSuccess else {
            throw GenerationError.entropyUnavailable
        }
        return value
    }

    func generate(excluding existing: Set<UInt32>) throws -> UInt32 {
        for _ in 0..<64 {
            let candidate = try randomValue() | 0x8000_0000
            if candidate != 0 && !existing.contains(candidate) { return candidate }
        }
        throw GenerationError.entropyUnavailable
    }
}

enum DeviceScreenConfigurationCodec {
    static let magic = Data("SCV1".utf8)
    static let maximumBytes = RideBLEGeneratedProtocolV1.maximumScreenConfigurationDocumentBytes
    private static let payloadVersion: UInt8 = 1

    static func encode(
        _ document: DeviceScreenConfigurationDocument,
        capabilities: DeviceScreenConfigurationCapabilities = .v1
    ) throws -> Data {
        try document.validate(capabilities: capabilities)
        var data = magic
        data.append(DeviceScreenConfigurationDocument.schemaVersion)
        data.append(UInt8(document.instances.count))
        data.appendWireUInt32LE(document.defaultInstanceID)
        for instance in document.instances {
            let name = Data(instance.name.utf8)
            let payload = try encodePayload(instance, capabilities: capabilities)
            data.appendWireUInt32LE(instance.id)
            data.append(instance.type.rawValue)
            data.append(instance.enabled ? 1 : 0)
            data.append(UInt8(name.count))
            data.appendWireUInt16LE(UInt16(payload.count))
            data.append(name)
            data.append(payload)
        }
        guard data.count + 4 <= Int(capabilities.maximumDocumentBytes) else {
            throw DeviceScreenConfigurationValidationError.documentTooLarge
        }
        data.appendWireUInt32LE(crc32(data))
        try document.validate(capabilities: capabilities, encodedByteCount: data.count)
        return data
    }

    static func decode(
        _ data: Data,
        capabilities: DeviceScreenConfigurationCapabilities = .v1
    ) throws -> DeviceScreenConfigurationDocument {
        guard data.count >= 14,
              data.count <= Int(capabilities.maximumDocumentBytes),
              data.prefix(4) == magic,
              crc32(data.dropLast(4)) == data.wireUInt32LE(at: data.count - 4) else {
            throw DeviceScreenConfigurationValidationError.invalidPayload
        }
        var reader = ScreenConfigurationDataReader(data: Data(data.dropLast(4)), offset: 4)
        guard try reader.byte() == DeviceScreenConfigurationDocument.schemaVersion else {
            throw DeviceScreenConfigurationValidationError.unsupportedSchema
        }
        let count = Int(try reader.byte())
        let defaultID = try reader.uint32()
        var instances: [DeviceScreenInstance] = []
        instances.reserveCapacity(count)
        for _ in 0..<count {
            let id = try reader.uint32()
            guard let type = ConfiguredDeviceScreenType(rawValue: try reader.byte()) else {
                throw DeviceScreenConfigurationValidationError.unsupportedType
            }
            let flags = try reader.byte()
            guard flags & ~1 == 0 else {
                throw DeviceScreenConfigurationValidationError.invalidPayload
            }
            let nameLength = Int(try reader.byte())
            let payloadLength = Int(try reader.uint16())
            let nameData = try reader.data(count: nameLength)
            guard let name = String(data: nameData, encoding: .utf8) else {
                throw DeviceScreenConfigurationValidationError.invalidName
            }
            let payload = try reader.data(count: payloadLength)
            instances.append(try decodeInstance(
                id: id,
                type: type,
                enabled: flags == 1,
                name: name,
                payload: payload
            ))
        }
        guard reader.isAtEnd else {
            throw DeviceScreenConfigurationValidationError.invalidPayload
        }
        let document = DeviceScreenConfigurationDocument(
            defaultInstanceID: defaultID,
            instances: instances
        )
        try document.validate(capabilities: capabilities, encodedByteCount: data.count)
        return document
    }

    static func crc32<S: Sequence>(_ bytes: S) -> UInt32 where S.Element == UInt8 {
        var crc = UInt32.max
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xedb8_8320 : 0)
            }
        }
        return ~crc
    }

    static func documentCRC(_ data: Data) -> UInt32? {
        guard data.count >= 4 else { return nil }
        return data.wireUInt32LE(at: data.count - 4)
    }

    private static func encodePayload(
        _ instance: DeviceScreenInstance,
        capabilities: DeviceScreenConfigurationCapabilities
    ) throws -> Data {
        var payload = Data([payloadVersion])
        switch instance.type {
        case .map, .mapPlusNavigation, .nearby:
            guard let profile = instance.mapProfile else {
                throw DeviceScreenConfigurationValidationError.invalidPayload
            }
            payload.append(contentsOf: [
                profile.minimumPolygonSize, profile.detailLevel,
                profile.routeLineWidth, profile.streetLineWidth,
                profile.positionMarkerScale, profile.zoomLevel,
            ])
            payload.appendWireUInt32LE(profile.visibilityMask)
            payload.append(contentsOf: [
                profile.labelDensity, profile.labelLanguageMode,
                profile.labelTextSize, profile.labelOrientation,
            ])
            if instance.type == .map || instance.type == .nearby {
                payload.append(profile.rotationMode)
            } else {
                payload.append(profile.birdsEyeEnabled ? 1 : 0)
                payload.append(profile.birdsEyePerspective)
                payload.append(profile.buildings3DEnabled ? 1 : 0)
                payload.append(profile.rotationMode)
                if capabilities.supportsMapNavigationStreetName {
                    payload.append(profile.streetNameShown ? 1 : 0)
                    if capabilities.supportsMapNavigationGuidanceSize {
                        payload.append(profile.guidanceSize)
                    }
                }
            }
        case .rideStats:
            guard let layout = instance.rideStatsLayout else {
                throw DeviceScreenConfigurationValidationError.invalidPayload
            }
            payload.append(1)
            payload.append(UInt8(layout.slots.count))
            payload.append(contentsOf: layout.slots.map(\.rawValue))
        case .navigation, .batteryStatus, .worldRadio, .elevation, .speed, .powerCadence, .clock, .music:
            break
        }
        return payload
    }

    private static func decodeInstance(
        id: UInt32,
        type: ConfiguredDeviceScreenType,
        enabled: Bool,
        name: String,
        payload: Data
    ) throws -> DeviceScreenInstance {
        var reader = ScreenConfigurationDataReader(data: payload)
        guard try reader.byte() == payloadVersion else {
            throw DeviceScreenConfigurationValidationError.unsupportedSchema
        }
        var mapProfile: DeviceScreenMapProfile?
        var rideStatsLayout: RideStatsLayout?
        switch type {
        case .map, .mapPlusNavigation, .nearby:
            // Map + Navigation: 21 bytes with the turn panel size; 20 from
            // firmware without it (size 6), 19 from firmware without the
            // street-name flag and 18 from firmware before rotation, both with
            // the street shown.
            let expectedCount = type == .map || type == .nearby ? 16 : 21
            let legacyNavigation = type == .mapPlusNavigation && payload.count == 18
            let withoutStreetName = legacyNavigation ||
                (type == .mapPlusNavigation && payload.count == 19)
            let withoutGuidanceSize = withoutStreetName ||
                (type == .mapPlusNavigation && payload.count == 20)
            guard payload.count == expectedCount || withoutGuidanceSize else {
                throw DeviceScreenConfigurationValidationError.invalidPayload
            }
            var profile = type == .map
                ? DeviceScreenMapProfile.mapDefault
                : (type == .nearby
                    ? DeviceScreenMapProfile.nearbyDefault
                    : DeviceScreenMapProfile.mapPlusNavigationDefault)
            profile.minimumPolygonSize = try reader.byte()
            profile.detailLevel = try reader.byte()
            profile.routeLineWidth = try reader.byte()
            profile.streetLineWidth = try reader.byte()
            profile.positionMarkerScale = try reader.byte()
            profile.zoomLevel = try reader.byte()
            profile.visibilityMask = try reader.uint32()
            profile.labelDensity = try reader.byte()
            profile.labelLanguageMode = try reader.byte()
            profile.labelTextSize = try reader.byte()
            profile.labelOrientation = try reader.byte()
            if type == .map || type == .nearby {
                profile.rotationMode = try reader.byte()
            } else {
                let birdsEye = try reader.byte()
                profile.birdsEyePerspective = try reader.byte()
                let buildings = try reader.byte()
                guard birdsEye <= 1, buildings <= 1 else {
                    throw DeviceScreenConfigurationValidationError.invalidPayload
                }
                profile.birdsEyeEnabled = birdsEye == 1
                profile.buildings3DEnabled = buildings == 1
                if !legacyNavigation {
                    profile.rotationMode = try reader.byte()
                }
                if !withoutStreetName {
                    let streetName = try reader.byte()
                    guard streetName <= 1 else {
                        throw DeviceScreenConfigurationValidationError.invalidPayload
                    }
                    profile.streetNameShown = streetName == 1
                }
                if !withoutGuidanceSize {
                    let size = try reader.byte()
                    guard DeviceScreenMapProfile.guidanceSizes.contains(size) else {
                        throw DeviceScreenConfigurationValidationError.invalidPayload
                    }
                    profile.guidanceSize = size
                }
            }
            mapProfile = profile
        case .rideStats:
            guard payload.count == 10,
                  try reader.byte() == 1,
                  try reader.byte() == RideStatsLayout.slotCount else {
                throw DeviceScreenConfigurationValidationError.unsupportedSchema
            }
            var slots: [RideStatsWidget] = []
            for _ in 0..<RideStatsLayout.slotCount {
                guard let widget = RideStatsWidget(rawValue: try reader.byte()) else {
                    throw DeviceScreenConfigurationValidationError.unsupportedWidget
                }
                slots.append(widget)
            }
            rideStatsLayout = RideStatsLayout(slots: slots)
        case .navigation, .batteryStatus, .worldRadio, .elevation, .speed, .powerCadence, .clock, .music:
            guard payload.count == 1 else {
                throw DeviceScreenConfigurationValidationError.invalidPayload
            }
        }
        guard reader.isAtEnd else {
            throw DeviceScreenConfigurationValidationError.invalidPayload
        }
        return DeviceScreenInstance(
            id: id,
            type: type,
            enabled: enabled,
            name: name,
            mapProfile: mapProfile,
            rideStatsLayout: rideStatsLayout
        )
    }
}

private struct ScreenConfigurationDataReader {
    let data: Data
    var offset = 0
    var isAtEnd: Bool { offset == data.count }

    mutating func byte() throws -> UInt8 {
        guard offset < data.count else {
            throw DeviceScreenConfigurationValidationError.invalidPayload
        }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func uint16() throws -> UInt16 {
        let value = try data(count: 2)
        return value.wireUInt16LE(at: 0)
    }

    mutating func uint32() throws -> UInt32 {
        let value = try data(count: 4)
        return value.wireUInt32LE(at: 0)
    }

    mutating func data(count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.count else {
            throw DeviceScreenConfigurationValidationError.invalidPayload
        }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }
}
