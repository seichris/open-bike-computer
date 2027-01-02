//
//  BLEManager.swift
//  BikeComputer
//
//  BLE Manager for connecting to ESP32 Bike Computer
//  Service UUID: 9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1800
//

import Foundation
import Combine
@preconcurrency import CoreBluetooth
import CryptoKit
import Security
#if canImport(UIKit)
import UIKit
#endif

extension Timer {
    nonisolated static func scheduledOnMainActor(
        withTimeInterval interval: TimeInterval,
        repeats: Bool,
        block: @escaping @MainActor @Sendable (Timer) -> Void
    ) -> Timer {
        scheduledTimer(
            withTimeInterval: interval,
            repeats: repeats
        ) { timer in
            MainActor.assumeIsolated {
                block(timer)
            }
        }
    }
}

nonisolated struct DeviceActiveMapDescriptor: Equatable, Sendable {
    let mapID: String
    let sessionID: String?
    let manifestReceipt: String?
    let displayName: String?
    let bounds: OfflineMapPreviewBounds?

    var stableIdentity: String {
        sessionID ?? manifestReceipt ?? mapID
    }

    var previewFilename: String {
        let boundsIdentity = bounds.map { value in
            [
                value.minLongitude,
                value.minLatitude,
                value.maxLongitude,
                value.maxLatitude,
            ]
            .map { String($0.bitPattern, radix: 16) }
            .joined(separator: ",")
        } ?? ""
        let identity = [
            mapID,
            sessionID ?? "",
            manifestReceipt ?? "",
            displayName ?? "",
            boundsIdentity,
        ].joined(separator: "\u{0}")
        let digest = SHA256.hash(data: Data(identity.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "device-map-\(digest).png"
    }

    init?(
        mapID: String,
        sessionID: String? = nil,
        manifestReceipt: String? = nil,
        displayName: String? = nil,
        boundsE7: [Int]? = nil
    ) {
        guard Self.isSafeMapID(mapID) else { return nil }
        self.mapID = mapID
        self.sessionID = sessionID.flatMap(Self.validSessionID)
        self.manifestReceipt = manifestReceipt.flatMap(Self.validReceipt)
        self.displayName = displayName.flatMap(Self.validDisplayName)
        self.bounds = boundsE7.flatMap { values in
            guard values.count == 4 else { return nil }
            return OfflineMapPreviewBounds(
                coordinates: values.map { Double($0) / 10_000_000 }
            )
        }
    }

    init?(statusObject: [String: Any]) {
        guard let mapID = statusObject["activeMapId"] as? String else {
            return nil
        }
        let bounds: [Int]? = (statusObject["activeMapBoundsE7"] as? [Any]).flatMap {
            guard $0.count == 4 else { return nil }
            var values: [Int] = []
            values.reserveCapacity(4)
            for item in $0 {
                guard let number = item as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID() else {
                    return nil
                }
                let value = number.doubleValue
                guard value.isFinite,
                      value.rounded(.towardZero) == value,
                      value >= Double(Int32.min),
                      value <= Double(Int32.max) else {
                    return nil
                }
                values.append(Int(value))
            }
            return values
        }
        self.init(
            mapID: mapID,
            sessionID: statusObject["activeSessionId"] as? String,
            manifestReceipt: statusObject["activeManifestReceipt"] as? String,
            displayName: statusObject["activeMapDisplayName"] as? String,
            boundsE7: bounds
        )
    }

    private static func isSafeMapID(_ value: String) -> Bool {
        guard !value.isEmpty,
              value.utf8.count <= 64,
              value != ".",
              value != ".." else {
            return false
        }
        return value.utf8.allSatisfy(isSafeIdentifierByte)
    }

    private static func validSessionID(_ value: String) -> String? {
        guard !value.isEmpty,
              value.utf8.count <= 80,
              value.first != ".",
              !value.contains(".."),
              value.utf8.allSatisfy(isSafeIdentifierByte) else {
            return nil
        }
        return value
    }

    private static func validReceipt(_ value: String) -> String? {
        guard value.utf8.count == 64,
              value.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...70).contains(byte) ||
                      (97...102).contains(byte)
              }) else {
            return nil
        }
        return value.lowercased()
    }

    private static func validDisplayName(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 80,
              trimmed.utf8.count <= 240,
              trimmed.unicodeScalars.allSatisfy({
                  !CharacterSet.controlCharacters.contains($0)
              }) else {
            return nil
        }
        return trimmed
    }

    private static func isSafeIdentifierByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) ||
            (97...122).contains(byte) || byte == 45 || byte == 46 || byte == 95
    }
}

struct NavigationWriteEndpoint {
    let maximumWriteLength: Int
    let expectsWriteResponse: Bool
    let canSend: () -> Bool
    let write: (Data) -> Void

    init(
        maximumWriteLength: Int,
        expectsWriteResponse: Bool = false,
        canSend: @escaping () -> Bool,
        write: @escaping (Data) -> Void
    ) {
        self.maximumWriteLength = maximumWriteLength
        self.expectsWriteResponse = expectsWriteResponse
        self.canSend = canSend
        self.write = write
    }
}

struct WorkoutTelemetryWriteEndpoint {
    let maximumWriteLength: Int
    let canSend: () -> Bool
    let write: (Data) -> Void

    init(
        maximumWriteLength: Int,
        canSend: @escaping () -> Bool = { true },
        write: @escaping (Data) -> Void
    ) {
        self.maximumWriteLength = maximumWriteLength
        self.canSend = canSend
        self.write = write
    }
}

private final class PendingRideBLEApplicationDelivery {
    let commandID: UUID
    let commandType: RideBLEApplicationCommandTypeV1
    let stateGeneration: UInt32
    let connectionGeneration: UInt64
    let memberCount: Int
    let completionHandlers: [() -> Void]
    let dropHandlers: [() -> Void]
    let failureHandlers: [() -> Void]
    var writes: [NavigationWrite] = []
    var physicallyDispatchedMembers: Set<Int> = []
    let admittedAtUptime = ProcessInfo.processInfo.systemUptime
    var physicallyCompletedAtUptime: TimeInterval?
    var retryCount = 0
    var acknowledgementTimer: Timer?
    var isFinished = false

    init(
        commandID: UUID,
        commandType: RideBLEApplicationCommandTypeV1,
        stateGeneration: UInt32,
        connectionGeneration: UInt64,
        memberCount: Int,
        completionHandlers: [() -> Void],
        dropHandlers: [() -> Void],
        failureHandlers: [() -> Void]
    ) {
        self.commandID = commandID
        self.commandType = commandType
        self.stateGeneration = stateGeneration
        self.connectionGeneration = connectionGeneration
        self.memberCount = memberCount
        self.completionHandlers = completionHandlers
        self.dropHandlers = dropHandlers
        self.failureHandlers = failureHandlers
    }
}

enum GPSPositionWriteRoute: Equatable {
    case nativeWithoutResponse
    case nativeWithResponse
    case navigationFallback
}

enum GPSPositionWriteRouting {
    static func route(
        hasNativeWriteWithResponse: Bool,
        hasNativeWriteWithoutResponse: Bool,
        payloadLength: Int,
        protectionOverhead: Int,
        withResponseMaximum: Int,
        withoutResponseMaximum: Int
    ) -> GPSPositionWriteRoute {
        let protectedLength = payloadLength + protectionOverhead
        if hasNativeWriteWithResponse,
           protectedLength <= withResponseMaximum {
            return .nativeWithResponse
        }
        if hasNativeWriteWithoutResponse,
           protectedLength <= withoutResponseMaximum {
            return .nativeWithoutResponse
        }
        return .navigationFallback
    }
}

enum WorkoutTelemetryWriteRoute: Equatable {
    case nativeWithResponse
    case navigationFallback
    case nativeWithoutResponse
}

enum WorkoutTelemetryWriteRouting {
    static func route(
        hasNativeWriteWithResponse: Bool,
        hasNativeWriteWithoutResponse: Bool,
        navigationExpectsWriteResponse: Bool
    ) -> WorkoutTelemetryWriteRoute {
        if hasNativeWriteWithResponse {
            return .nativeWithResponse
        }
        // Prefer the acknowledged fallback over a dedicated unacknowledged
        // characteristic. Both transports share one ordered queue, so a
        // write-without-response credit stall at the priority head would also
        // block GPS, settings, and transfer traffic behind the workout pair.
        if navigationExpectsWriteResponse {
            return .navigationFallback
        }
        if hasNativeWriteWithoutResponse {
            return .nativeWithoutResponse
        }
        return .navigationFallback
    }
}

nonisolated struct MapTransferHTTPStatusContext: Equatable, Sendable {
    let deviceID: String
    let selectedDeviceID: String?
    let connectionEpoch: UInt64
    let transferGeneration: UInt32
    let authorizationDigest: String
}

enum DeviceBLEProtocol {
    static let serviceUUIDString = RideBLEGeneratedProtocolV1.serviceUUID
    static let navigationCharacteristicUUIDString =
        RideBLEGeneratedProtocolV1.navigationUUID
    static let authCharacteristicUUIDString =
        RideBLEGeneratedProtocolV1.authUUID
    static let routeGeometryCharacteristicUUIDString =
        RideBLEGeneratedProtocolV1.routeUUID
    static let gpsPositionCharacteristicUUIDString =
        RideBLEGeneratedProtocolV1.gpsUUID
    static let settingsCharacteristicUUIDString =
        RideBLEGeneratedProtocolV1.settingsUUID
    static let workoutTelemetryCharacteristicUUIDString =
        RideBLEGeneratedProtocolV1.workoutUUID
    static let rideAutomationCharacteristicUUIDString =
        RideBLEGeneratedProtocolV1.rideAutomationUUID
    static let screenConfigurationCharacteristicUUIDString =
        RideBLEGeneratedProtocolV1.screenConfigurationUUID
    static let deviceInformationServiceUUIDString = "180A"
    static let modelNumberCharacteristicUUIDString = "2A24"
    static let firmwareRevisionCharacteristicUUIDString = "2A26"
    static let hardwareRevisionCharacteristicUUIDString = "2A27"
    static let manufacturerNameCharacteristicUUIDString = "2A29"

    static let routeGeometryFallbackPrefix = "MAPR"
    static let gpsPositionFallbackPrefix = "GPSP"
    static let settingsFallbackPrefix = "MSET"
    static let workoutTelemetryFallbackPrefix = "WTLM"
    static let rideAutomationFallbackPrefix = "RAUT"
    static let mapTransferControlPrefix = "MTRN"
    static let mapTransferStatusPrefix = "MSTS"
    static let mapTransferStatusChunkPrefix = "MSTC"
    static let deviceTransferControlPrefix = "DTRN"
    static let deviceTransferStatusPrefix = "DSTS"
    static let deviceTransferStatusChunkPrefix = "DSTC"
    static let deviceTransferSessionReadyPrefix = "DRDY"
    static let rendererMetricsRequestPrefix = "RDMS"
    static let rendererMetricsResponsePrefix = "RDMT"
    static let rendererMetricsChunkPrefix = "RDMC"
    static let rendererBenchmarkMarkerPrefix = "RBM1"
    static let rendererBenchmarkSamplePrefix = "RBS1"
    static let rendererBenchmarkSampleCoalescingKey = "renderer.benchmark.sample"
    static let rendererBenchmarkWindowPrefix = "RBW1"
    static let deviceCapabilitiesPrefix =
        RideBLEGeneratedProtocolV1.capabilityRequestMagic
    static let deviceCapabilitiesV2Prefix =
        RideBLEGeneratedProtocolV1.capabilityResponseMagic
    static let soundPlayPrefix = "SNDP"
    static let powerButtonHonkPrefix = "SNDH"
    static let powerButtonHonkStatusPrefix = "SNHA"
    static let destinationCatalogChunkPrefix = "DLST"
    static let destinationRequestPrefix =
        RideBLEGeneratedProtocolV1.destinationRequestMagic
    static let destinationStatusPrefix = "DNST"
    /// Development firmware can still send World Radio requests. The app no
    /// longer offers radio, so these frames are consumed and ignored.
    static let worldRadioRequestPrefix =
        RideBLEGeneratedProtocolV1.worldRadioRequestMagic
    static let workoutStartRequestPrefix =
        RideBLEGeneratedProtocolV1.workoutStartRequestMagic
    static let rideDeliveryCommandPrefix =
        RideBLEGeneratedProtocolV1.applicationCommandMagic
    static let rideDeliveryAcknowledgementPrefix =
        RideBLEGeneratedProtocolV1.applicationAcknowledgementMagic
    static let deviceSoundsCapabilityMask = UInt8(truncatingIfNeeded:
        RideBLEGeneratedProtocolV1.deviceSoundsFeature)
    static let powerButtonHonkCapabilityMask = UInt8(truncatingIfNeeded:
        RideBLEGeneratedProtocolV1.powerButtonHonkFeature)
    static let powerButtonHonkAcknowledgementCapabilityMask = UInt8(
        truncatingIfNeeded:
            RideBLEGeneratedProtocolV1.powerButtonHonkAckFeature
    )
    static let independentMapProfilesCapabilityMask = UInt8(
        truncatingIfNeeded:
            RideBLEGeneratedProtocolV1.independentMapProfilesFeature
    )
    static let extendedMapVisibilityCapabilityMask = UInt8(
        truncatingIfNeeded:
            RideBLEGeneratedProtocolV1.extendedMapVisibilityFeature
    )
    static let batteryStatusScreenCapabilityMask = UInt8(
        truncatingIfNeeded:
            RideBLEGeneratedProtocolV1.batteryStatusScreenFeature
    )
    static let destinationPickerCapabilityMask = UInt8(truncatingIfNeeded:
        RideBLEGeneratedProtocolV1.destinationPickerFeature)
    static let workoutTelemetryCapabilityMask = UInt8(truncatingIfNeeded:
        RideBLEGeneratedProtocolV1.workoutTelemetryFeature)
    static let birdsEyeMapNavigationExtendedCapabilityMask: UInt8 = 1 << 0
    static let birdsEyeMapNavigationPerspectiveExtendedCapabilityMask: UInt8 = 1 << 1
    static let birdsEyeMapNavigationStrongerPerspectiveExtendedCapabilityMask: UInt8 = 1 << 2
    static let streetLabelsCapabilityMask =
        RideBLEGeneratedProtocolV1.streetLabelsFeature
    static let birdsEyeMapNavigationCapabilityMask =
        RideBLEGeneratedProtocolV1.birdsEyeMapNavigationFeature
    static let birdsEyeMapNavigationPerspectiveCapabilityMask =
        RideBLEGeneratedProtocolV1.birdsEyePerspectiveFeature
    static let birdsEyeMapNavigationStrongerPerspectiveCapabilityMask =
        RideBLEGeneratedProtocolV1.birdsEyeStrongerPerspectiveFeature
    static let osm3DBuildingsCapabilityMask =
        RideBLEGeneratedProtocolV1.osm3DBuildingsFeature
    static let mapPoisCapabilityMask =
        RideBLEGeneratedProtocolV1.extendedMapPoisFeature
    static let explicitInvalidGPSHeadingCapabilityMask =
        RideBLEGeneratedProtocolV1.explicitInvalidGpsHeadingFeature
    static let scopedWatchControllerCapabilityMask =
        RideBLEGeneratedProtocolV1.scopedWatchControllerFeature
    static let rideAutomationCapabilityMask =
        RideBLEGeneratedProtocolV1.rideAutomationV2Feature
    static let remoteDeviceDebugCapabilityMask =
        RideBLEGeneratedProtocolV1.remoteDeviceDebugFeature
    static let gpsPositionQualityV1CapabilityMask =
        RideBLEGeneratedProtocolV1.gpsPositionQualityV1Feature
    static let rendererDiagnosticsCapabilityMask =
        RideBLEGeneratedProtocolV1.rendererDiagnosticsFeature
    static let automaticDisplayOffCapabilityMask =
        RideBLEGeneratedProtocolV1.automaticDisplayOffFeature
    static let displayInactivityTimeoutsCapabilityMask =
        RideBLEGeneratedProtocolV1.displayInactivityTimeoutsFeature
    static let rideDiagnosticsCapabilityMask =
        RideBLEGeneratedProtocolV1.rideDiagnosticsFeature
    static let detailedRideDiagnosticsCapabilityMask =
        RideBLEGeneratedProtocolV1.detailedRideDiagnosticsFeature
    static let rideDeliveryAcknowledgementCapabilityMask =
        RideBLEGeneratedProtocolV1.rideDeliveryAckFeature
    static let worldRadioCapabilityMask =
        RideBLEGeneratedProtocolV1.worldRadioFeature
    static let screenConfigurationCapabilityMask =
        RideBLEGeneratedProtocolV1.screenConfigurationV1Feature
    static let rendererBenchmarkSampleCapabilityMask =
        RideBLEGeneratedProtocolV1.rendererBenchmarkSampleFeature
    static let watchGPSMotionEvidenceV1CapabilityMask =
        RideBLEGeneratedProtocolV1.watchGpsMotionEvidenceV1Feature
    static let topographicContoursCapabilityMask =
        RideBLEGeneratedProtocolV1.topographicContoursFeature
    static let deviceCapabilitiesVersion =
        RideBLEGeneratedProtocolV1.currentClientVersion
    static let routeReferenceTrackCoalescingKey = "route-reference-track"
    static let workoutTelemetryFrameLength = 16
    static let workoutTelemetryOriginFrameLength = 28
    static let workoutTelemetryCoreCoalescingKey = "workout-telemetry-core"
    static let workoutTelemetryExtendedCoalescingKey =
        "workout-telemetry-extended"
    static let workoutTelemetryOriginCoalescingKey =
        "workout-telemetry-origin"
    static let workoutTelemetryMotionCoalescingKey =
        "workout-telemetry-motion"
    static let navigationSnapshotCoalescingKey = "navigation-snapshot"
    static let gpsPositionCoalescingKey = "gps-position"
    static let automaticDisplayOffSettingCoalescingKey =
        "automatic-display-off-setting"
    static let displayInactivityTimeoutsSettingCoalescingKey =
        "display-inactivity-timeouts-setting"
    static let routeElevationProgressCoalescingKey = "route-elevation-progress"
    static let routeElevationAcknowledgementBytes = 16
    // Large enough for the worst schema-v1 three-favorite catalog at the
    // minimum BLE write length, without retaining a long stale GPS backlog.
    static let fallbackWriteQueueCapacity = 64

    static let serviceRoadsVisibilityMask: Int32 = 1 << 10
    static let tracksVisibilityMask: Int32 = 1 << 11
    static let extendedVisibilityMarker: Int32 = 1 << 12
    static let contoursVisibilityMask: Int32 = 1 << 13
    static let poiShopsVisibilityMask: Int32 = 1 << 18
    static let poiRestaurantsAndCafesVisibilityMask: Int32 = 1 << 19
    static let poiPublicToiletsVisibilityMask: Int32 = 1 << 20
    static let poiGasStationsVisibilityMask: Int32 = 1 << 21
    static let poiBicycleServicesVisibilityMask: Int32 = 1 << 22
    static let defaultStreetWidth: Int32 = 4

    static let brightnessSettingID: UInt8 = 12
    static let enabledScreensSettingID: UInt8 = 13
    static let defaultScreenSettingID: UInt8 = 14
    static let disconnectedSleepTimeoutSettingID: UInt8 = 15
    static let mapPlusNavigationMinPolygonSizeSettingID: UInt8 = 16
    static let mapPlusNavigationDetailLevelSettingID: UInt8 = 17
    static let mapPlusNavigationRouteLineWidthSettingID: UInt8 = 18
    static let mapPlusNavigationZoomLevelSettingID: UInt8 = 19
    static let mapPlusNavigationVisibilityMaskSettingID: UInt8 = 20
    static let mapPlusNavigationStreetLineWidthSettingID: UInt8 = 21
    static let mapPlusNavigationPositionMarkerScaleSettingID: UInt8 = 22
    static let phoneBatteryLevelSettingID: UInt8 = 23
    static let phoneBatteryChargingSettingID: UInt8 = 24
    static let mapPlusNavigationBirdsEyeViewSettingID: UInt8 = 25
    static let mapPlusNavigationBirdsEyePerspectiveSettingID: UInt8 = 26
    static let mapLabelDensitySettingID: UInt8 = 27
    static let mapLabelLanguageModeSettingID: UInt8 = 28
    static let mapLabelTextSizeSettingID: UInt8 = 29
    static let mapLabelOrientationSettingID: UInt8 = 30
    static let mapPlusNavigationLabelDensitySettingID: UInt8 = 31
    static let mapPlusNavigationLabelLanguageModeSettingID: UInt8 = 32
    static let mapPlusNavigationLabelTextSizeSettingID: UInt8 = 33
    static let mapPlusNavigationLabelOrientationSettingID: UInt8 = 34
    static let mapPlusNavigation3DBuildingsSettingID: UInt8 = 35
    static let mapPlusNavigationRotationSettingID: UInt8 = 37
    static let automaticDisplayOffSettingID: UInt8 = 36
    static let displayInactivityTimeoutsSettingID: UInt8 = 38
    /// One friend-marker size (percent, 100–300) for every device map screen.
    static let friendMarkerScaleSettingID: UInt8 = 39
    static let friendMarkerScaleSettingCoalescingKey = "friend-marker-scale-setting"
    static let currentScreenMaskMarker: Int32 = 1 << 30
    static let defaultMapStreetLabelsEnabled = true
    static let defaultMapPlusNavigationStreetLabelsEnabled = false
    static let defaultStreetLabelDensity = 2
    static let defaultStreetLabelLanguageMode = 2
    static let defaultStreetLabelTextSize = 0
    static let defaultStreetLabelOrientation = 1
    static let defaultDisplayDimAfterSeconds = 15
    static let defaultDisplayOffAfterSeconds = 45

    static func displayInactivityTimeoutsSettingValue(
        dimAfterSeconds: Int,
        displayOffAfterSeconds: Int
    ) -> Int32? {
        guard (5...600).contains(dimAfterSeconds),
              (10...3_600).contains(displayOffAfterSeconds),
              displayOffAfterSeconds >= dimAfterSeconds + 5,
              let dim = UInt16(exactly: dimAfterSeconds),
              let off = UInt16(exactly: displayOffAfterSeconds) else {
            return nil
        }
        return Int32(bitPattern: UInt32(dim) | (UInt32(off) << 16))
    }

    static func displayInactivityTimeouts(
        fromSettingValue value: Int32
    ) -> (dimAfterSeconds: Int, displayOffAfterSeconds: Int)? {
        let packed = UInt32(bitPattern: value)
        let dim = Int(UInt16(truncatingIfNeeded: packed))
        let off = Int(UInt16(truncatingIfNeeded: packed >> 16))
        guard displayInactivityTimeoutsSettingValue(
            dimAfterSeconds: dim,
            displayOffAfterSeconds: off
        ) != nil else {
            return nil
        }
        return (dim, off)
    }

    static var serviceUUID: CBUUID { CBUUID(string: serviceUUIDString) }
    static var navigationCharacteristicUUID: CBUUID { CBUUID(string: navigationCharacteristicUUIDString) }
    static var authCharacteristicUUID: CBUUID { CBUUID(string: authCharacteristicUUIDString) }
    static var routeGeometryCharacteristicUUID: CBUUID { CBUUID(string: routeGeometryCharacteristicUUIDString) }
    static var gpsPositionCharacteristicUUID: CBUUID { CBUUID(string: gpsPositionCharacteristicUUIDString) }
    static var settingsCharacteristicUUID: CBUUID { CBUUID(string: settingsCharacteristicUUIDString) }
    static var workoutTelemetryCharacteristicUUID: CBUUID {
        CBUUID(string: workoutTelemetryCharacteristicUUIDString)
    }
    static var rideAutomationCharacteristicUUID: CBUUID {
        CBUUID(string: rideAutomationCharacteristicUUIDString)
    }
    static var screenConfigurationCharacteristicUUID: CBUUID {
        CBUUID(string: screenConfigurationCharacteristicUUIDString)
    }
    static var deviceInformationServiceUUID: CBUUID { CBUUID(string: deviceInformationServiceUUIDString) }
    static var modelNumberCharacteristicUUID: CBUUID { CBUUID(string: modelNumberCharacteristicUUIDString) }
    static var firmwareRevisionCharacteristicUUID: CBUUID { CBUUID(string: firmwareRevisionCharacteristicUUIDString) }
    static var hardwareRevisionCharacteristicUUID: CBUUID { CBUUID(string: hardwareRevisionCharacteristicUUIDString) }
    static var manufacturerNameCharacteristicUUID: CBUUID { CBUUID(string: manufacturerNameCharacteristicUUIDString) }

    static func phoneBatteryPercentage(from batteryLevel: Float) -> Int32? {
        guard batteryLevel >= 0, batteryLevel <= 1 else { return nil }
        return Int32((batteryLevel * 100).rounded())
    }

    static func phoneBatteryChargingValue(isCharging: Bool) -> Int32 {
        isCharging ? 1 : 0
    }

    static func normalizedStreetLabelDensity(_ density: Int) -> Int {
        (1...3).contains(density) ? density : defaultStreetLabelDensity
    }

    static func effectiveStreetLabelDensity(
        enabled: Bool,
        density: Int
    ) -> Int32 {
        enabled ? Int32(normalizedStreetLabelDensity(density)) : 0
    }

    static func absoluteStreetWidth(fromLegacyBoost boost: Double) -> Double {
        normalizedStreetWidth(Double(defaultStreetWidth) + boost)
    }

    static func normalizedStreetWidth(_ width: Double) -> Double {
        min(max(width, 1), 24)
    }

    static func normalizedBrightnessPercent(_ value: Double) -> Double {
        guard value.isFinite else { return 100 }
        return min(max(value.rounded(), 5), 100)
    }

    static func legacyStreetWidthBoost(fromAbsoluteWidth width: Int32) -> Int32 {
        min(max(width, 1), 24) - defaultStreetWidth
    }

    static func hardwareLabel(model: String?, hardware: String?) -> String {
        if let model, !model.isEmpty {
            return model
        }
        if let hardware, !hardware.isEmpty {
            return hardware
        }
        return ""
    }
}

enum DeviceScreenSettingsTransportPolicy {
    static func usesLegacySettings(
        supportsScreenConfiguration: Bool
    ) -> Bool {
        !supportsScreenConfiguration
    }
}

enum DevicePacketRouting {
    static func sendPreferredThenFallback(
        preferred: () -> Bool,
        fallback: () -> Bool
    ) -> Bool {
        if preferred() {
            return true
        }
        return fallback()
    }
}

enum DeviceTransferPacketRoutingPolicy {
    static func usesNavigationFallback(
        firmwareMaintenanceActive: Bool,
        maintenanceReconnect: Bool
    ) -> Bool {
        firmwareMaintenanceActive || maintenanceReconnect
    }
}

enum DeviceSound: UInt8, CaseIterable, Identifiable {
    case bellDing = 1
    // The horn and rotating-bell recordings were removed from the firmware.
    // Their raw values stay decodable so legacy device state and persisted
    // settings parse, but they are never offered or sent: firmware keeps raw
    // values 2, 3 and 5 reserved and rejects them.
    case plasticBicycleHorn = 2
    case rotatingBicycleBell = 3
    case squeezeHorn = 5

    var id: UInt8 { rawValue }

    /// The sounds the current firmware plays; the picker offers exactly these.
    static let allCases: [DeviceSound] = [
        .bellDing,
    ]

    static let defaultSelection: DeviceSound = .bellDing
    static let defaultVolumePercent: Double = 70

    /// A legacy or persisted value that the current firmware no longer plays
    /// falls back to the default instead of selecting a rejected ID.
    static func selectable(_ sound: DeviceSound) -> DeviceSound {
        allCases.contains(sound) ? sound : defaultSelection
    }

    static func normalizedVolumePercent(_ volumePercent: Double) -> Double {
        guard volumePercent.isFinite else { return defaultVolumePercent }
        return min(max(volumePercent, 0), 100)
    }

    func playPacket(volumePercent: Double) -> Data {
        let volume = UInt8(Self.normalizedVolumePercent(volumePercent).rounded())
        var packet = Data(DeviceBLEProtocol.soundPlayPrefix.utf8)
        packet.append(rawValue)
        packet.append(volume)
        return packet
    }

    func powerButtonHonkPacket(
        enabled: Bool,
        volumePercent: Double,
        requestID: UInt32? = nil
    ) -> Data {
        let volume = UInt8(Self.normalizedVolumePercent(volumePercent).rounded())
        var packet = Data(DeviceBLEProtocol.powerButtonHonkPrefix.utf8)
        if let requestID {
            packet.append(UInt8(truncatingIfNeeded: requestID))
            packet.append(UInt8(truncatingIfNeeded: requestID >> 8))
            packet.append(UInt8(truncatingIfNeeded: requestID >> 16))
            packet.append(UInt8(truncatingIfNeeded: requestID >> 24))
        }
        packet.append(enabled ? 1 : 0)
        packet.append(rawValue)
        packet.append(volume)
        return packet
    }

    var title: String {
        switch self {
        case .bellDing:
            return String(localized: "Bell Ding")
        case .plasticBicycleHorn:
            return String(localized: "Bicycle Horn (Legacy)")
        case .rotatingBicycleBell:
            return String(localized: "Rotating Bicycle Bell (Legacy)")
        case .squeezeHorn:
            return String(localized: "Squeeze Horn (Legacy)")
        }
    }

    var systemImage: String {
        switch self {
        case .bellDing:
            return "bell.fill"
        case .plasticBicycleHorn:
            return "speaker.wave.2.fill"
        case .rotatingBicycleBell:
            return "bell.circle.fill"
        case .squeezeHorn:
            return "speaker.wave.3.fill"
        }
    }
}

typealias DeviceScreen = RideBLELegacyScreenV1

extension RideBLELegacyScreenV1: Identifiable {
    var id: Int { rawValue }
    var bit: Int { 1 << rawValue }

    var title: String { wireType.title }

    /// Every screen the shared wire contract defines, including World Radio.
    static var allScreensMask: Int {
        allCases.reduce(0) { $0 | $1.bit }
    }

    /// Screens the app can show, enable or make default. World Radio keeps its
    /// wire value for installed firmware, but the app no longer offers it.
    static var appScreensMask: Int {
        allScreensMask & ~worldRadio.bit
    }

    /// Extension screens are opt-in so existing riders keep their cycle.
    static var defaultScreensMask: Int {
        appScreensMask & ~elevation.bit
    }

    static var legacyScreensMask: Int {
        appScreensMask & ~(batteryStatus.bit | elevation.bit)
    }

    /// Matches the firmware cycle: Elevation follows Ride Stats.
    static var displayOrder: [DeviceScreen] {
        [.mapPlusNavigation, .rideStats, .elevation, .map, .navigation,
         .batteryStatus]
    }

    /// A stored World Radio bit is dropped; the other stored screens are kept.
    static func normalizedMask(_ rawMask: Int) -> Int {
        normalizedMask(rawMask, supportedMask: appScreensMask)
    }

    static func normalizedMask(_ rawMask: Int, supportedMask: Int) -> Int {
        let availableMask = supportedMask & appScreensMask
        let mask = rawMask & availableMask
        return mask == 0 ? availableMask : mask
    }

    static func fallbackDefault(for rawDefault: Int, mask rawMask: Int) -> DeviceScreen {
        fallbackDefault(for: rawDefault, mask: rawMask, supportedMask: appScreensMask)
    }

    static func fallbackDefault(for rawDefault: Int,
                                mask rawMask: Int,
                                supportedMask: Int) -> DeviceScreen {
        let mask = normalizedMask(rawMask, supportedMask: supportedMask)
        let candidate = DeviceScreen(rawValue: rawDefault) ?? .mapPlusNavigation
        if mask & candidate.bit != 0 {
            return candidate
        }
        return displayOrder.first { mask & $0.bit != 0 } ?? .mapPlusNavigation
    }
}

enum DisconnectedSleepTimeout: Int, CaseIterable, Identifiable {
    case oneMinute = 60
    case twoMinutes = 120
    case fiveMinutes = 300
    case tenMinutes = 600
    case never = 0

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .oneMinute:
            return String(localized: "1 min")
        case .twoMinutes:
            return String(localized: "2 min")
        case .fiveMinutes:
            return String(localized: "5 min")
        case .tenMinutes:
            return String(localized: "10 min")
        case .never:
            return String(localized: "Never")
        }
    }

    var settingValue: Int32 {
        Int32(rawValue)
    }

    static func normalized(rawValue: Int) -> DisconnectedSleepTimeout {
        DisconnectedSleepTimeout(rawValue: rawValue) ?? .twoMinutes
    }
}

enum DisplayDimTimeout: Int, CaseIterable, Identifiable {
    case fiveSeconds = 5
    case fifteenSeconds = 15
    case thirtySeconds = 30
    case oneMinute = 60
    case twoMinutes = 120

    var id: Int { rawValue }

    var title: String {
        rawValue < 60 ? String(localized: "\(rawValue) sec") : String(localized: "\(rawValue / 60) min")
    }

    static func normalized(rawValue: Int) -> DisplayDimTimeout {
        DisplayDimTimeout(rawValue: rawValue) ?? .fifteenSeconds
    }
}

enum DisplayOffTimeout: Int, CaseIterable, Identifiable {
    case thirtySeconds = 30
    case fortyFiveSeconds = 45
    case oneMinute = 60
    case twoMinutes = 120
    case fiveMinutes = 300
    case tenMinutes = 600

    var id: Int { rawValue }

    var title: String {
        rawValue < 60 ? String(localized: "\(rawValue) sec") : String(localized: "\(rawValue / 60) min")
    }

    static func normalized(rawValue: Int) -> DisplayOffTimeout {
        DisplayOffTimeout(rawValue: rawValue) ?? .fortyFiveSeconds
    }
}

enum BLEPairingAuthenticator {
    private static let key = SymmetricKey(data: Data("BikeComputer BLE v1 local pairing key".utf8))

    static func makeNonce() -> String? {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func isValidServerResponse(_ response: String, nonce: String) -> Bool {
        let parts = response.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0] == "SERVER",
              parts[1] == Substring(nonce) else {
            return false
        }

        return constantTimeEquals(String(parts[2]), hmacHex("server|\(nonce)"))
    }

    static func clientProof(nonce: String) -> String {
        hmacHex("client|\(nonce)")
    }

    static func authMessage(from data: Data) -> String? {
        let trimmed = data.trimmedTrailingNullsAndWhitespace
        if let message = String(data: trimmed, encoding: .utf8) {
            return message
        }

        let printable = trimmed.filter { byte in
            byte == 0x0A || byte == 0x0D || (byte >= 0x20 && byte <= 0x7E)
        }
        guard !printable.isEmpty else { return nil }

        return String(data: Data(printable), encoding: .utf8)
    }

    private static func hmacHex(_ message: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return code.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }

        var diff: UInt8 = 0
        for index in left.indices {
            diff |= left[index] ^ right[index]
        }
        return diff == 0
    }
}

private extension Data {
    var trimmedTrailingNullsAndWhitespace: Data {
        var end = endIndex
        while end > startIndex {
            let byte = self[index(before: end)]
            guard byte == 0 || byte == 0x0A || byte == 0x0D || byte == 0x20 else {
                break
            }
            end = index(before: end)
        }
        return self[startIndex..<end]
    }

    var hexPreview: String {
        prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}

private extension CBCharacteristicProperties {
    var debugDescription: String {
        var names: [String] = []
        if contains(.broadcast) { names.append("broadcast") }
        if contains(.read) { names.append("read") }
        if contains(.writeWithoutResponse) { names.append("writeWithoutResponse") }
        if contains(.write) { names.append("write") }
        if contains(.notify) { names.append("notify") }
        if contains(.indicate) { names.append("indicate") }
        if contains(.authenticatedSignedWrites) { names.append("authenticatedSignedWrites") }
        if contains(.extendedProperties) { names.append("extendedProperties") }
        if contains(.notifyEncryptionRequired) { names.append("notifyEncryptionRequired") }
        if contains(.indicateEncryptionRequired) { names.append("indicateEncryptionRequired") }
        return names.isEmpty ? "none" : names.joined(separator: ",")
    }
}

enum MapNavigationBirdsEyePerspective: Int, CaseIterable, Identifiable {
    case gentle = 0
    case standard = 1
    case strong = 2
    case veryStrong = 3
    case maximum = 4

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .gentle: return String(localized: "Gentle")
        case .standard: return String(localized: "Standard")
        case .strong: return String(localized: "Strong")
        case .veryStrong: return String(localized: "Very Strong")
        case .maximum: return String(localized: "Maximum")
        }
    }

    static let baselineCases: [Self] = [.gentle, .standard, .strong]

    func supportedValue(supportsStrongerPerspectives: Bool) -> Self {
        supportsStrongerPerspectives || rawValue <= Self.strong.rawValue
            ? self
            : .strong
    }

    static func normalized(rawValue: Int) -> Self {
        Self(rawValue: rawValue) ?? .standard
    }
}

private enum MapPlusNavigationDefaults {
    static let minPolygonSize: Double = 0
    static let detailLevel = 0
    static let routeLineWidth = Double(DeviceScreenMapProfile.defaultRouteLineWidth)
    static let streetLineWidth: Double = 4
    static let positionMarkerScale: Double = 2
    static let zoomLevel = 2
    static let showBuildings = false
    static let showGreenSpace = false
    static let showPaths = false
    static let showTracks = false
    static let showMajorRoads = true
    static let showLocalStreets = true
    static let showServiceRoads = false
    static let showWater = true
    static let showRailways = false
    static let showOtherAreas = false
    static let showContours = false
}

private final class WeakBLEManagerSendableBox: @unchecked Sendable {
    weak var value: BLEManager?

    init(_ value: BLEManager) {
        self.value = value
    }
}

struct DeviceTransferResourceSnapshot: Equatable {
    let internalFree: UInt32
    let internalLargest: UInt32
    let dmaFree: UInt32
    let dmaLargest: UInt32
    let psramFree: UInt32
    let psramLargest: UInt32
    let minimumInternalFree: UInt32
    let minimumInternalLargest: UInt32
    let minimumDmaFree: UInt32
    let minimumDmaLargest: UInt32
    let minimumPsramFree: UInt32
    let minimumPsramLargest: UInt32
    let workerStackHighWaterBytes: UInt32
    let internalOwnerStackHighWaterBytes: UInt32
    let phase: String
}

struct DeviceTransferWiFiStartFailure: Equatable {
    struct Memory: Equatable {
        let internalFree: UInt32
        let internalLargest: UInt32
        let dmaFree: UInt32
        let dmaLargest: UInt32
    }

    let step: String
    let espError: Int32
    let before: Memory
    let after: Memory
}

/// Delivery of the latest issue marker sent to Bicino. Firmware does not
/// acknowledge markers, so `.sent` proves only a successful BLE write.
struct DiagnosticsIssueMarkerDelivery: Equatable {
    enum State: Equatable {
        case pending
        case sent
        case notDelivered
    }

    let sequence: UInt32
    let incidentID: UUID?
    var state: State
}

enum DiagnosticsIssueMarkerRetryPolicy {
    static let maximumAttemptCount = 3
    static let retryDelay: TimeInterval = 1
}

enum SettingWriteRetryPolicy {
    static let maximumAttemptCount = 3
    static let retryDelay: TimeInterval = 1
}

#if HOST_TESTING
final class BLEScanDriverForTesting {
    struct Start: Equatable {
        let serviceUUIDs: [String]
        let allowsDuplicates: Bool
    }

    var isPoweredOn = true
    private(set) var isScanning = false
    private(set) var starts: [Start] = []
    private(set) var stopCount = 0

    func start(serviceUUIDs: [CBUUID], allowsDuplicates: Bool) {
        isScanning = true
        starts.append(Start(
            serviceUUIDs: serviceUUIDs.map(\.uuidString),
            allowsDuplicates: allowsDuplicates
        ))
    }

    func stop() {
        stopCount += 1
        isScanning = false
    }
}
#endif

@MainActor
class BLEManager: NSObject, ObservableObject {
    // MARK: - Published Properties
    @Published var isScanning: Bool = false
    @Published var isConnected: Bool = false
    @Published var isNavigationReady: Bool = false
    @Published var supportsDeviceSettings: Bool = false
    @Published private(set) var supportsAutomaticDisplayOff: Bool = false
    @Published private(set) var supportsDisplayInactivityTimeouts: Bool = false
    @Published var supportsDeviceSounds: Bool = false
    @Published var supportsPowerButtonHonk: Bool = false
    @Published var supportsPowerButtonHonkAcknowledgement: Bool = false
    @Published private(set) var supportsIndependentMapProfiles: Bool = false
    @Published private(set) var supportsExtendedMapVisibility: Bool = false
    @Published private(set) var supportsBirdsEyeMapNavigation: Bool = false
    @Published private(set) var supportsBirdsEyeMapNavigationPerspective: Bool = false
    @Published private(set) var supportsBirdsEyeMapNavigationStrongerPerspective: Bool = false
    @Published private(set) var supportsBatteryStatusScreen: Bool = false
    @Published private(set) var supportsDestinationPicker: Bool = false
    @Published private(set) var supportsWorkoutTelemetry: Bool = false
    @Published private(set) var supportsRideAutomation: Bool = false
    @Published private(set) var supportsStreetLabels: Bool = false
    @Published private(set) var supports3DBuildings: Bool = false
    @Published private(set) var supportsMapPois: Bool = false
    @Published private(set) var supportsMapNavigationOrientation = false
    @Published private(set) var navigationBatterySaving: Bool?
    /// The palette the Bicino reports for all its map screens; nil when its
    /// firmware has only one.
    @Published private(set) var mapTheme: RideBLEMapThemeV1?
    @Published private(set) var supportsGroupRiders = false
    @Published private(set) var supportsFriendMarkerScale = false
    /// The connected firmware draws the Clock screen, so it wants local time.
    @Published private(set) var supportsClockScreen = false
    /// Route elevation profiles (ELV1) and the optional Elevation screen.
    @Published private(set) var supportsRouteElevation = false
    /// The two-line detour display: the saved route (RTK1) drawn under the
    /// detour window. Without it a detour replaces the route window.
    @Published private(set) var supportsRouteReferenceTrack = false
    /// Showing a configured screen on request (SCSW), for Siri and Shortcuts.
    @Published private(set) var supportsScreenActivation = false
    /// The device's languages (extended bit 14): CAP2 record 7, map setting
    /// 42 and two-part turn instructions. This app does not navigate a Bicino
    /// without it (`navigationRequiresFirmwareUpdate`).
    @Published private(set) var supportsDeviceLanguage = false
    /// The connected device's languages and letters (CAP2 record 7).
    @Published private(set) var deviceLanguageRecord: DeviceLanguageRecordV1?
    /// The rider's "Bicino language" choice. Nil follows the app's language.
    @Published var deviceLanguageOverride: RideBLEDeviceLanguageV1? {
        didSet {
            guard deviceLanguageOverride != oldValue, !loadingLanguagePreference else { return }
            if let deviceID = connectedDeviceID {
                languagePreferences[deviceID] = deviceLanguageOverride
            }
            sendDeviceLanguageSettingIfNeeded()
        }
    }
    var onRouteElevationAcknowledgement: ((Data) -> Void)?
    /// Shared by the iPhone map and every bike-computer map screen.
    @Published private(set) var friendMarkerScale: FriendMarkerScale = .normal
    var onSocialAcknowledgement: ((Data) -> Void)?
    @Published private(set) var supportsTerrainExperiments = false
    @Published private(set) var supportsNavigation3DTerrain = false
    @Published private(set) var supportsFineHillshade = false
    @Published private(set) var supportsTopographicContours = false
    @Published private(set) var supportsExplicitInvalidGPSHeading: Bool = false
    @Published private(set) var supportsScopedWatchController: Bool = false
    @Published private(set) var watchControllerIDHex: String?
    @Published private(set) var watchControllerOperationStatus: String?
    @Published private(set) var watchControllerOperationError: String?
    @Published private(set) var watchConnectivityState =
        PhoneWatchConnectivityStateV1()
    @Published private(set) var supportsRemoteDeviceDebug: Bool = false
    @Published private(set) var supportsGPSPositionQualityV1: Bool = false
    @Published private(set) var supportsRendererDiagnostics: Bool = false
    @Published private(set) var supportsRendererBenchmarkSample: Bool = false
    @Published private(set) var supportsRideDiagnostics: Bool = false
    @Published private(set) var supportsDetailedRideDiagnostics: Bool = false
    @Published private(set) var supportsRideDeliveryAcknowledgement: Bool = false
    /// Development firmware may still advertise World Radio. The app never
    /// offers the screen; this only keeps the screen mask in the current
    /// protocol so the firmware drops a previously enabled radio screen.
    private(set) var firmwareAdvertisesWorldRadio = false
    @Published private(set) var supportsScreenConfiguration: Bool = false
    @Published private(set) var supportsWatchGPSMotionEvidenceV1: Bool = false
    @Published private(set) var supportsWorkoutZonesV1: Bool = false
    private var workoutZoneSequence: UInt32 = 0
    @Published private(set) var rideTransportPhase:
        RideBLETransportPhaseV1 = .idle
    @Published private(set) var rideRecoveryMessage: String?
    @Published private(set) var rideTransportFailureReason:
        RideBLETransportFailureReasonV1?
    @Published private(set) var rendererDiagnosticsSnapshotJSON: String?
    @Published private(set) var rendererDiagnosticsStatus = "unavailable"
    @Published private(set) var rendererDiagnosticsRevision: UInt64 = 0
    @Published private(set) var powerButtonHonkConfigurationError: String?
    @Published private(set) var hasReceivedDeviceCapabilities: Bool = false
    @Published var peripheralName: String = ""
    @Published private(set) var displayMetadata: DeviceDisplayMetadata?
    @Published private(set) var positionSourceMetadata: DevicePositionSourceMetadata?
    var deviceHasGNSSReceiver: Bool { positionSourceMetadata?.hasGNSSReceiver == true }
    var isEPaperDevice: Bool { displayMetadata?.isEPaper == true || firmwareTarget == "WAVESHARE_EPAPER_397" }
    var supportsDisplayBrightness: Bool { displayMetadata?.supportsBrightness ?? !isEPaperDevice }
    var supportsTapToCycle: Bool { displayMetadata?.supportsTapToCycle ?? !isEPaperDevice }
    var supportsContinuousCamera: Bool { displayMetadata?.supportsContinuousCamera ?? !isEPaperDevice }
    var supportsDisconnectedSleep: Bool { displayMetadata?.supportsDisconnectedSleep ?? !isEPaperDevice }
    @Published var hardwareLabel: String = ""
    @Published var signalStrength: Int = 0
    @Published var centralStateDescription: String = "unknown"
    @Published var trustedPeripheralDescription: String = "none"
    @Published private(set) var knownDevices: [KnownBikeComputerDevice] = []
    @Published private(set) var hasEverConnectedBikeComputer = false
    @Published private(set) var discoveredDevices: [DiscoveredBikeComputerDevice] = []
    @Published private(set) var isDiscoveringDevices = false
    @Published private(set) var currentScanPurpose: BLEScanPurpose = .none
    @Published private(set) var nearbyBicinoCandidate: DiscoveredBikeComputerDevice?
    @Published private(set) var isApplicationActive = false
    @Published private(set) var isOpportunisticDiscoverySuppressed = false
    private var isOpportunisticDiscoveryEnabled = true
    @Published private(set) var observedIdentityMismatchDeviceIDs: Set<String> = []
    @Published private(set) var activeDeviceID: String?
    private let languagePreferences = DeviceLanguagePreferences()
    private var loadingLanguagePreference = false
    @Published private(set) var connectedDeviceID: String? {
        didSet {
            guard connectedDeviceID != oldValue else { return }
            lastSentDeviceLanguage = nil
            loadingLanguagePreference = true
            deviceLanguageOverride = connectedDeviceID.flatMap { languagePreferences[$0] }
            loadingLanguagePreference = false
        }
    }
    /// The Bicino iOS last refused to connect to because that Bicino lost its
    /// Bluetooth bond with this iPhone (`BLEBondLossPolicy`).
    @Published private(set) var bluetoothPairingLostDeviceID: String?
    @Published private(set) var pairingPrompt: BikeComputerPairingPrompt?
    @Published private(set) var isPairingConfirmationSubmitting = false
    @Published private(set) var completedPairingGeneration: UInt64 = 0
    @Published private(set) var pairingStatusMessage: String?
    @Published private(set) var pairingError: String?
    @Published private(set) var deviceOperationDeviceID: String?
    @Published private(set) var deviceFeedbackDeviceID: String?
    @Published var debugEvents: [String] = []
    var isExplicitDiscoveryPending: Bool {
        explicitDiscoveryRequested && currentScanPurpose != .explicitDiscovery
    }
    weak var diagnosticsRecorder: RideDiagnosticsRecorder? {
        didSet {
            DispatchQueue.main.async { [weak self] in
                self?.sendDiagnosticsCaptureBindingIfNeeded()
            }
        }
    }
    private var nextDiagnosticsMarkerSequence: UInt32 = 1
    private var diagnosticsCaptureBindingGeneration: UInt64 = 0
    @Published private(set) var diagnosticsIssueMarkerDelivery: DiagnosticsIssueMarkerDelivery?
#if HOST_TESTING
    private var diagnosticsIssueMarkerRetryDelay = DiagnosticsIssueMarkerRetryPolicy.retryDelay
    private var settingWriteRetryDelay = SettingWriteRetryPolicy.retryDelay
#else
    private let diagnosticsIssueMarkerRetryDelay = DiagnosticsIssueMarkerRetryPolicy.retryDelay
    private let settingWriteRetryDelay = SettingWriteRetryPolicy.retryDelay
#endif
    // The latest send of each setting ID; a retry yields to any newer send.
    private var settingWriteGeneration: UInt64 = 0
    private var latestSettingWriteGenerations: [UInt8: UInt64] = [:]
    @Published var mapTransferModeEnabled: Bool = false
    @Published var mapTransferBaseURL: URL?
    @Published var mapTransferAccessPointSSID: String?
    @Published var mapTransferActiveMapId: String = ""
    @Published var mapTransferActiveSessionId: String = ""
    @Published private(set) var activeDeviceMap: DeviceActiveMapDescriptor?
    @Published private(set) var deviceMapLibrary: DeviceMapLibrary?
    private var deviceMapLibraryPages = DeviceMapLibraryPages()
    private var pendingMapLibraryCommandID: String?
    @Published private(set) var mapSelectionHealth: MapSelectionHealth?
    private var mapSelectionHealthProjection = MapSelectionHealthProjection()
    private var mapSelectionHealthDeviceID: String?
    private var mapSelectionHealthConnectionEpoch: UInt64?
    @Published private(set) var activeMapManifestReceipt: String = ""
    @Published private(set) var activeMapRendererFormat: Int?
    @Published private(set) var activeMapLabelProfileVersion: Int?
    @Published private(set) var activeMapLabelLanguages: [String] = []
    @Published private(set) var activeMapFontAssetHealthy: Bool = false
    @Published private(set) var activeMapPoiProfileVersion: Int?
    @Published private(set) var activeMapPoiIndexProfileVersion: Int?
    @Published private(set) var activeMapPoiDataHealthy = false
    @Published private(set) var activeMapPoiIndexHealthy = false
    @Published private(set) var activeMapTopographyProfileVersion: Int?
    @Published private(set) var activeMapTopographySectionHealthy = false
    @Published private(set) var activeMapContourLayerIncluded = false
    @Published private(set) var activeMapTopographyQualityMode = ""
    @Published private(set) var activeMapContourMinorIntervalM: Int?
    @Published private(set) var activeMapContourIndexIntervalM: Int?
    @Published private(set) var activeMapContourNoDataMillionths: Int?
    @Published private(set) var activeMapContainsContours = false
    @Published private(set) var activeMapTopographySourcePolicyReceiptPrefix = ""
    /// E-paper firmware reads contour maps but never draws contour lines.
    var topographicContoursAvailable: Bool {
        supportsTopographicContours && !isEPaperDevice &&
            (activeMapRendererFormat == 4 ||
             (activeMapRendererFormat == 5 && activeMapContourLayerIncluded)) &&
            activeMapTopographyProfileVersion == 1 &&
            activeMapTopographySectionHealthy
    }
    @Published var mapTransferActivationStatus: String = "idle"
    @Published var mapTransferActivationSequence: UInt32?
    @Published var mapTransferActivationSessionId: String = ""
    @Published var mapTransferActivationMapId: String = ""
    @Published var mapTransferActivationStep: Int?
    @Published var mapTransferActivationStepCount: Int?
    @Published var mapTransferActivationProgress: Int?
    @Published var mapTransferActivationOwnerRecoveryCode: String?
    @Published var mapTransferActivationTerminalCode: String?
    @Published var mapTransferActivationError: String?
    @Published var mapTransferLastError: String?
    @Published var mapTransferStatusDescription: String = "unknown"
    @Published private(set) var hasFreshMapTransferStatus = false
    /// The device boot that reported this connection's map transfer status:
    /// `selectionHealth.bootID`, a fresh 128-bit value every boot. Nil until a
    /// fresh status reports one, and always on firmware without it.
    private(set) var mapTransferBootID: String?
    /// Map-stream signers the connected bike verifies (`keyId=SHA256(key)`),
    /// from its authenticated map transfer status; nil until it reports them.
    @Published private(set) var mapTransferStreamTrust: [String]?
    @Published private(set) var mapOperationStatus: DeviceMapOperationReceipt?
    @Published private(set) var mapOperationObservationGeneration: UInt64 = 0
    @Published private(set) var mapOperationConnectionEpoch: UInt64 = 0
    @Published var deviceTransferMode: String = ""
    @Published var deviceTransferBaseURL: URL?
    @Published var deviceTransferAccessPointSSID: String?
    @Published private(set) var deviceTransferAccessPointPassphrase: String?
    @Published private(set) var deviceTransferNetworkTransport: String?
    @Published private(set) var deviceTransferNetworkSSID: String?
    @Published private(set) var deviceTransferUsedHotspotFallback = false
    @Published private(set) var deviceTransferHotspotFallbackReason: String?
    @Published var deviceTransferSessionToken: String?
    @Published private(set) var deviceTransferTLSCertificateSHA256: String?
    @Published private(set) var deviceTransferTLSIdentityVersion: UInt32 = 0
    @Published private(set) var deviceTransferPendingTLSCertificateSHA256: String?
    @Published private(set) var deviceTransferPendingTLSIdentityVersion: UInt32 = 0
    @Published private(set) var deviceTransferGeneration: UInt32 = 0
    @Published private(set) var deviceTransferRemoteStatusRevision: UInt32 = 0
    @Published private(set) var supportsSecureDeviceTransferV1 = false
    @Published private(set) var supportsSignedMapStreamV1 = false
    @Published private(set) var supportsMapOperationsV1 = false
    @Published private(set) var supportsFirmwareMaintenanceV1 = false
    @Published private(set) var deviceTransferLegacyArchivePolicy: String?
    @Published private(set) var deviceTransferLastErrorCode: String?
    @Published private(set) var deviceTransferLastErrorMessage: String?
    @Published private(set) var deviceTransferLastErrorSequence: UInt64?
    @Published private(set) var diagnosticsCaptureStatus: DiagnosticsCaptureStatus?
    @Published private(set) var diagnosticsLiveTail: DiagnosticsFirmwareLiveTail?
    @Published private(set) var deviceTransferStatusRevision: UInt64 = 0
    /// Counts compact session messages. They fill in only the session fields,
    /// so they never count as a fresh device status.
    private(set) var deviceTransferSessionReadyRevision: UInt64 = 0
    @Published private(set) var deviceTransferResourceSnapshot:
        DeviceTransferResourceSnapshot?
    @Published private(set) var deviceTransferWiFiStartFailure:
        DeviceTransferWiFiStartFailure?
    @Published private(set) var firmwareMaintenanceActive = false
    @Published private(set) var firmwareMaintenanceStage = "normal"
    @Published private(set) var firmwareOperation: FirmwareOperationReceipt?
    @Published private(set) var firmwareMaintenanceCorrelation: UInt32 = 0
    @Published private(set) var firmwareMaintenanceReconnectExpected = false
    @Published private(set) var deviceStorageBackend: String?
    /// The device's live position-source report (`DSTS.positionSource`);
    /// nil until a status carried it, and for older firmware.
    @Published private(set) var devicePositionSourceStatus: DevicePositionSourceStatus?
    /// When the latest position-source report arrived, so the app can show
    /// a stale report as stale even when its values did not change.
    @Published private(set) var devicePositionSourceStatusReceivedAt: Date?
    @Published private(set) var deviceStoragePowerCycleRequired: Bool?
    @Published var firmwareTarget: String = ""
    @Published var firmwareVersion: String = ""
    @Published var firmwareBuild: Int = 0
    @Published var firmwareGitSha: String = ""
    @Published var firmwareUpdateStatus: String = "unknown"
    @Published private(set) var firmwareOTAEligible: Bool?
    @Published private(set) var firmwareOTAEligibilityCode: String?
    @Published private(set) var firmwareInactivePartition: String?
    @Published private(set) var firmwareMaximumImageBytes: Int?
    @Published private(set) var firmwareRunningPartition: String?
    @Published private(set) var firmwareBuildProfile: String?
    @Published private(set) var firmwareOTAState: String?
    @Published private(set) var firmwareBootSequence: UInt32?
    @Published private(set) var firmwareBootFingerprint: UInt32?
    @Published private(set) var firmwareBootNormalReady = false
    @Published private(set) var firmwareBootMaintenance = false
    @Published var firmwareUpdateReceivedBytes: Int = 0
    @Published var firmwareUpdateTotalBytes: Int = 0
    @Published private(set) var firmwareFlashOwnerStackHighWaterBytes: UInt32?
    @Published var firmwareUpdateLastError: String?
    @Published var deviceHasSDCard: Bool?
    @Published var deviceMapStateKnown = false
    @Published var deviceMapFoundForCurrentLocation: Bool?
    @Published private(set) var supportsDeviceMapLibrary = false
    @Published var deviceMapBlockCount: Int = 0
    
    // MARK: - Map Settings (persisted for UI display)
    @Published var minPolygonSize: Double = 0
    @Published var detailLevel: Int = 2
    @Published var routeLineWidth = Double(DeviceScreenMapProfile.defaultRouteLineWidth)
    @Published var streetLineWidth: Double = 4
    @Published var positionMarkerScale: Double = 2
    @Published var mapRotationMode: Int = 0 // 0=North Up, 1=Course Up
    @Published var zoomLevel: Int = 3 // 0-5: 0=closest, 5=farthest
    @Published var mapLabelsEnabled = DeviceBLEProtocol.defaultMapStreetLabelsEnabled
    @Published var mapLabelDensity = DeviceBLEProtocol.defaultStreetLabelDensity
    @Published var mapLabelLanguageMode = DeviceBLEProtocol.defaultStreetLabelLanguageMode
    @Published var mapLabelTextSize = DeviceBLEProtocol.defaultStreetLabelTextSize
    @Published var mapLabelOrientation = DeviceBLEProtocol.defaultStreetLabelOrientation
    @Published var mapPlusNavigationMinPolygonSize = MapPlusNavigationDefaults.minPolygonSize
    @Published var mapPlusNavigationDetailLevel = MapPlusNavigationDefaults.detailLevel
    @Published var mapPlusNavigationRouteLineWidth = MapPlusNavigationDefaults.routeLineWidth
    @Published var mapPlusNavigationStreetLineWidth = MapPlusNavigationDefaults.streetLineWidth
    @Published var mapPlusNavigationPositionMarkerScale = MapPlusNavigationDefaults.positionMarkerScale
    @Published var mapPlusNavigationZoomLevel = MapPlusNavigationDefaults.zoomLevel
    @Published var mapPlusNavigationBirdsEyeViewEnabled = true
    @Published var mapPlusNavigationBirdsEyePerspective: MapNavigationBirdsEyePerspective = .standard
    @Published var mapPlusNavigation3DBuildingsEnabled = true
    @Published var mapPlusNavigationRotationMode: Int = 1
    @Published var mapPlusNavigationLabelsEnabled =
        DeviceBLEProtocol.defaultMapPlusNavigationStreetLabelsEnabled
    @Published var mapPlusNavigationLabelDensity = DeviceBLEProtocol.defaultStreetLabelDensity
    @Published var mapPlusNavigationLabelLanguageMode = DeviceBLEProtocol.defaultStreetLabelLanguageMode
    @Published var mapPlusNavigationLabelTextSize = DeviceBLEProtocol.defaultStreetLabelTextSize
    @Published var mapPlusNavigationLabelOrientation = DeviceBLEProtocol.defaultStreetLabelOrientation
    @Published var tapToSwitchScreens: Bool = false
    @Published var enabledDeviceScreensMask: Int = DeviceScreen.defaultScreensMask
    @Published var defaultDeviceScreen: DeviceScreen = .mapPlusNavigation
    @Published var deviceBrightnessPercent: Double = 100
    @Published var automaticDisplayOffEnabled: Bool = true
    @Published var displayDimTimeout: DisplayDimTimeout = .fifteenSeconds
    @Published var displayOffTimeout: DisplayOffTimeout = .fortyFiveSeconds
    @Published var disconnectedSleepTimeout: DisconnectedSleepTimeout = .twoMinutes
    @Published var deviceSoundsEnabled: Bool = false
    @Published var selectedDeviceSound: DeviceSound = .defaultSelection
    @Published var deviceSoundVolumePercent: Double = DeviceSound.defaultVolumePercent
    @Published var isPowerButtonHonkEnabled: Bool = false
    private var isLoadingSettings = true
    private var shouldApply3DBuildingVisibilityDefault = false
    
    // Feature Visibility
    @Published var showBuildings: Bool = true
    @Published var showGreenSpace: Bool = true
    @Published var showPaths: Bool = true
    @Published var showTracks: Bool = true
    @Published var showMajorRoads: Bool = true
    @Published var showLocalStreets: Bool = true
    @Published var showServiceRoads: Bool = true
    @Published var showWater: Bool = true
    @Published var showRailways: Bool = true
    @Published var showOtherAreas: Bool = true
    @Published var showContours = false
    @Published var showPOIShops = true
    @Published var showPOIRestaurantsAndCafes = true
    @Published var showPOIPublicToilets = true
    @Published var showPOIGasStations = true
    @Published var showPOIBicycleServices = true
    @Published var mapPlusNavigationShowBuildings = MapPlusNavigationDefaults.showBuildings {
        didSet {
            if !isLoadingSettings && oldValue != mapPlusNavigationShowBuildings {
                shouldApply3DBuildingVisibilityDefault = false
                UserDefaults.standard.set(
                    mapPlusNavigationShowBuildings,
                    forKey: SettingsKeys.mapPlusNavigationShowBuildings
                )
                UserDefaults.standard.set(
                    false,
                    forKey: SettingsKeys.mapPlusNavigationBuildingVisibilityDefaultPending
                )
            }
        }
    }
    @Published var mapPlusNavigationShowGreenSpace = MapPlusNavigationDefaults.showGreenSpace
    @Published var mapPlusNavigationShowPaths = MapPlusNavigationDefaults.showPaths
    @Published var mapPlusNavigationShowTracks = MapPlusNavigationDefaults.showTracks
    @Published var mapPlusNavigationShowMajorRoads = MapPlusNavigationDefaults.showMajorRoads
    @Published var mapPlusNavigationShowLocalStreets = MapPlusNavigationDefaults.showLocalStreets
    @Published var mapPlusNavigationShowServiceRoads = MapPlusNavigationDefaults.showServiceRoads
    @Published var mapPlusNavigationShowWater = MapPlusNavigationDefaults.showWater
    @Published var mapPlusNavigationShowRailways = MapPlusNavigationDefaults.showRailways
    @Published var mapPlusNavigationShowOtherAreas = MapPlusNavigationDefaults.showOtherAreas
    @Published var mapPlusNavigationShowContours = MapPlusNavigationDefaults.showContours
    @Published var mapPlusNavigationShowPOIShops = false
    @Published var mapPlusNavigationShowPOIRestaurantsAndCafes = false
    @Published var mapPlusNavigationShowPOIPublicToilets = false
    @Published var mapPlusNavigationShowPOIGasStations = false
    @Published var mapPlusNavigationShowPOIBicycleServices = false
    @Published var showRouteOverlay: Bool = true
    @Published var showCurrentPosition: Bool = true
    
    // MARK: - BLE UUIDs (matching ESP32)
    private let serviceUUID = DeviceBLEProtocol.serviceUUID
    private let characteristicUUID = DeviceBLEProtocol.navigationCharacteristicUUID
    private let authCharacteristicUUID = DeviceBLEProtocol.authCharacteristicUUID
    private let routeGeometryCharacteristicUUID = DeviceBLEProtocol.routeGeometryCharacteristicUUID
    private let gpsPositionCharacteristicUUID = DeviceBLEProtocol.gpsPositionCharacteristicUUID
    private let settingsCharacteristicUUID = DeviceBLEProtocol.settingsCharacteristicUUID
    private let workoutTelemetryCharacteristicUUID =
        DeviceBLEProtocol.workoutTelemetryCharacteristicUUID
    private let rideAutomationCharacteristicUUID =
        DeviceBLEProtocol.rideAutomationCharacteristicUUID
    private let screenConfigurationCharacteristicUUID =
        DeviceBLEProtocol.screenConfigurationCharacteristicUUID
    private let deviceInformationServiceUUID = DeviceBLEProtocol.deviceInformationServiceUUID
    private let modelNumberCharacteristicUUID = DeviceBLEProtocol.modelNumberCharacteristicUUID
    private let firmwareRevisionCharacteristicUUID = DeviceBLEProtocol.firmwareRevisionCharacteristicUUID
    private let hardwareRevisionCharacteristicUUID = DeviceBLEProtocol.hardwareRevisionCharacteristicUUID
    private let manufacturerNameCharacteristicUUID = DeviceBLEProtocol.manufacturerNameCharacteristicUUID
    
    // MARK: - Private Properties
    private var centralManager: CBCentralManager!
    private var pendingBluetoothRestoration: (() -> Void)?
    private var pendingRestoredPeripheralIdentifiers: Set<UUID> = []
    private var restoredSessionAwaitingAdvertisement: UUID?
    private var connectedPeripheral: CBPeripheral?
    private var navigationCharacteristic: CBCharacteristic?
    private var authCharacteristic: CBCharacteristic?
    private var routeGeometryCharacteristic: CBCharacteristic?
    private var gpsPositionCharacteristic: CBCharacteristic?
    private var settingsCharacteristic: CBCharacteristic?
    private var workoutTelemetryCharacteristic: CBCharacteristic?
    private var rideAutomationCharacteristic: CBCharacteristic?
    private var screenConfigurationCharacteristic: CBCharacteristic?
    let deviceScreenConfigurationController =
        DeviceScreenConfigurationController()
    let deviceScreenActivationClient = DeviceScreenActivationClient()
    private var workoutTelemetryWriteEndpointForTesting: WorkoutTelemetryWriteEndpoint?
    var workoutMotionUptime = { ProcessInfo.processInfo.systemUptime }
    private var deviceInformation: [CBUUID: String] = [:]
    private var navigationWriteEndpoint: NavigationWriteEndpoint?
    private var navigationWriteQueue = NavigationWriteQueue(
        maxCount: DeviceBLEProtocol.fallbackWriteQueueCapacity,
        // One complete workout pair plus the latest destination status,
        // maneuver snapshot, transfer control, and transfer status must
        // coexist while an acknowledged write is in flight.
        priorityMaxCount: 6
    )
    private var lastNavigationQueuePendingLogAt = Date.distantPast
#if DEBUG
    private var navigationQueueMetricsTimer: Timer?
    private var lastNavigationQueueMetricsUptime: TimeInterval = 0
#endif
    @Published private(set) var isConnecting: Bool = false
    private var isPairingMode: Bool = false
    private var pendingAuthNonce: String?
    private enum AuthFlowState {
        case idle
        case waitingForInfo
        case legacy(nonce: String)
        case pairing
        case awaitingPairingConfirmation
        case owner(clientNonce: String, serverNonce: String?, deviceID: String, ownerID: Data, ownerKey: Data)
        case authenticated
    }
    private var authFlowState: AuthFlowState = .idle
    private var authenticatedWriteSession: AuthenticatedBLEWriteSession?
    private var queuedAuthMessages: [Data] = []
    private var authInfoFallbackTimer: Timer?
    private var authInfoAttempts = 0
    private var capabilityRecoveryTimer: Timer?
    private let deviceRegistry = BikeComputerDeviceRegistry()
    private var pendingPairingSession: DevicePairingSession?
    private var pendingPairingMaterial: DevicePairingMaterial?
    private var pendingPairingCandidate: DiscoveredBikeComputerDevice?
    private var ownershipLifecycle = BLEOwnershipLifecycle()
    private var ownerAuthenticationUsesProvisionalKey = false
    private weak var watchConnectivityCoordinator:
        (any PhoneWatchControllerTransporting)?
    private enum PendingWatchControllerOperation {
        case staging(WatchControllerCredentialV1)
        case requestingProof(
            WatchControllerCredentialV1,
            challenge: Data
        )
        case committing(WatchControllerCredentialV1)
        case promoting(UUID)
        case revoking(deviceID: String, controllerID: Data)

        var awaitsFirmwareResponse: Bool {
            switch self {
            case .staging, .committing, .revoking:
                return true
            case .requestingProof, .promoting:
                return false
            }
        }

        var diagnosticPhase: String {
            switch self {
            case .staging: return "staging"
            case .requestingProof: return "requesting_proof"
            case .committing: return "committing"
            case .promoting: return "promoting"
            case .revoking: return "revoking"
            }
        }
    }
    private var pendingWatchControllerOperation:
        PendingWatchControllerOperation? {
        didSet { updateWatchControllerDeadline() }
    }
    private var watchControllerDeadline: Timer?
    // Limit automatic retries across reconnects. A new Watch availability
    // transition or a confirmed controller permits enrollment again.
    private var enrollmentTimeouts: [String: Int] = [:]
    private var hasReceivedWatchControllerStatus = false
    private var pendingDeregistrationDeviceID: String?
    private var pendingRenameDeviceID: String?
    private var deviceOperationTimeoutTimer: Timer?
    /// A deregistration whose link ended before its receipt arrived. The
    /// outcome is read from this Bicino the next time it is reached.
    private var deregistrationConfirmationDeviceID: String?
    private var deregistrationConfirmationTimer: Timer?
#if HOST_TESTING
    private var deregistrationConfirmationTimeout =
        BLEDeregistrationConfirmationPolicy.timeout
#else
    private let deregistrationConfirmationTimeout =
        BLEDeregistrationConfirmationPolicy.timeout
#endif
    private var pendingConnectionAfterDisconnect: UUID?
    private var pendingScannedConnectionIdentifier: UUID?
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var discoveryFreshnessTimer: Timer?
    private var pendingScanStartWorkItem: DispatchWorkItem?
    private var lastPhysicalScanStoppedAt: Date?
    private var unknownScanObservationGate =
        BLEUnknownScanObservationGate()
#if HOST_TESTING
    private var scanDriverForTesting: BLEScanDriverForTesting?
    private(set) var watchDirectRideReconciliationRequestForTesting:
        WatchDirectRideReconciliationRequestV1?
#endif
    private var opportunisticSelectionTimer: Timer?
    private var opportunisticCandidateExpiryTimer: Timer?
    private var discoveryGeneration: UInt64 = 0
    private var activeDiscoveryGeneration: UInt64?
    private var opportunisticObservations:
        [UUID: BLEDiscoveryObservation] = [:]
    private var isNearbyBicinoCandidatePresented = false
    private var explicitDiscoveryRequested = false
    private var isExplicitDiscoveryPausedForCandidate = false
    private var isUnknownDeviceDiscoverySuspended = false
    private var pairingDiscoveryOrigin: BLEDiscoveryOrigin?
    private var locallyForgottenPeripheralIdentifiers: Set<UUID> = []
    
    private var autoReconnect: Bool = true
    // An authenticated owner may operate settings without owning the ride.
    private var phoneLease = PhoneRideLeaseV1()
    private var leaseTimer: Timer?
    private var phoneRecording = false
    private var connectedWatchYield = false
    private var exclusiveWatchHandoff: Bool {
        watchDirectRidePreparedDeviceID != nil && !connectedWatchYield
    }
    private func hasActiveConnectedWatchPreparation(for deviceID: String?) -> Bool {
        guard let deviceID else { return false }
        return connectedWatchYield && watchDirectRidePreparedDeviceID == deviceID
    }
    @Published private(set) var watchLeadsRide = false
    @Published private(set) var linkStatus: BicinoLinkStatusV1?
    @Published private(set) var linkOperationError: String?
    private struct PendingStatusReply {
        let sequence: UInt64
        let reply: (BicinoLinkStatusV1?) -> Void
    }
    private var statusReplies: [String: PendingStatusReply] = [:]
    private var statusQuerySequence: UInt64 = 0
    private var latestAppliedStatusSequence: UInt64 = 0
    private var musicLifecycle = false
    // A scoped-Watch-capable legacy build accepts ordinary LEASE_CLAIM on
    // explicit rider handback. Pre-Watch firmware has no LEASE_* commands.
    // The full demand/heartbeat/release lifecycle requires explicit leases.
    private var acceptsLeaseClaimCommand: Bool {
        phoneLease.explicitLease || (phoneLease.negotiated && supportsScopedWatchController)
    }
    private var mayWriteRide: Bool {
        !watchLeadsRide && (phoneLease.maySendRide || phoneLease.phase == .disconnected ||
            (phoneLease.negotiated && !phoneLease.explicitLease))
    }

    private static func legacyWatchLeadDefaultsKey(for deviceID: String) -> String {
        "ble.watchLead.v1." + deviceID
    }

    private func clearLegacyWatchLeadPersistence(for deviceID: String?) {
        guard let deviceID else { return }
        UserDefaults.standard.removeObject(
            forKey: Self.legacyWatchLeadDefaultsKey(for: deviceID)
        )
    }

    private func restoreWatchLeadForConnectedDevice() -> Bool {
        guard let deviceID = connectedDeviceID else { return false }
        clearLegacyWatchLeadPersistence(for: deviceID)
        return hasActiveConnectedWatchPreparation(for: deviceID)
    }

    private func invalidateLease() {
        leaseTimer?.invalidate()
        leaseTimer = nil
        phoneLease.disconnected()
        linkStatus = nil
        watchLeadsRide = false
        musicLifecycle = false
        linkOperationError = nil
        statusQuerySequence = 0
        latestAppliedStatusSequence = 0
        let replies = Array(statusReplies.values)
        statusReplies.removeAll()
        for entry in replies { entry.reply(nil) }
    }

    private func setWatchLead(_ active: Bool, observedAt sequence: UInt64? = nil) {
        // An unsolicited handoff or refusal supersedes all outstanding polls.
        // A poll reply supersedes only earlier polls. A second poll may already
        // have been sent while the first was in flight.
        latestAppliedStatusSequence = max(latestAppliedStatusSequence, sequence ?? statusQuerySequence)
        watchLeadsRide = active
        if active {
            phoneLease.yield()
            discardRideWrites()
        } else {
            clearLegacyWatchLeadPersistence(for: connectedDeviceID)
        }
    }

    private func releaseObservedWatchLead(refreshStatus: Bool = false, observedAt sequence: UInt64? = nil) {
        phoneLease.clearYield()
        setWatchLead(false, observedAt: sequence)
        if refreshStatus, isConnected, phoneLease.explicitLease {
            refreshLinkStatus()
        }
        if phoneLease.explicitLease {
            driveLease()
        } else if isConnected, phoneLease.negotiated {
            _ = reduceRideTransport(.leaseAccepted(
                generation: rideTransportStateMachine.generation,
                leaseGeneration: 1
            ))
            if let endpoint = navigationWriteEndpoint {
                flushPendingNavigationWrites(endpoint: endpoint)
            }
        }
    }

    private func discardRideWrites() {
        cancelPendingRideApplicationDeliveries(notifyFailure: false)
        navigationWriteQueue.removeRideWrites()
    }

    func setPhoneRecording(_ value: Bool) {
        phoneRecording = value
        driveLease()
    }

    func continueOnPhone() {
        guard watchLeadsRide, phoneLease.negotiated else { return }
        if !acceptsLeaseClaimCommand {
            if connectedWatchYield,
               let deviceID = watchDirectRidePreparedDeviceID,
               let preparationID = watchDirectRidePreparationID {
                endWatchDirectRidePreparation(
                    deviceID: deviceID,
                    preparationID: preparationID,
                    exactRelease: true
                )
            } else {
                releaseObservedWatchLead()
            }
            return
        }
        phoneLease.continueOnPhone()
        driveLease()
    }

    private func beginOwnerNegotiation() {
        phoneLease.authenticated(yielded: watchLeadsRide)
        isNavigationReady = true
        if !firmwareMaintenanceReconnectExpected {
            requestDeviceCapabilities()
        }
    }

    private func receivedOwnerCapabilities(_ flags: UInt32) {
        guard phoneLease.phase == .negotiating else { return }
        let explicit = flags & RideBLEGeneratedProtocolV1.extendedExplicitLeaseFeature != 0
        musicLifecycle = explicit && flags & RideBLEGeneratedProtocolV1.extendedMusicLifecycleFeature != 0
        phoneLease.capabilities(explicit: explicit)
        if !explicit && !watchLeadsRide {
            // Pre-Watch and shipping non-explicit firmware grant the owner its
            // lease at sign-in and auto-reclaim on owner writes.
            _ = reduceRideTransport(.leaseAccepted(
                generation: rideTransportStateMachine.generation, leaseGeneration: 1
            ))
        }
        if explicit {
            refreshLinkStatus()
            driveLease()
        }
        if let endpoint = navigationWriteEndpoint { flushPendingNavigationWrites(endpoint: endpoint) }
    }

    private func driveLease() {
        let canDrive = phoneLease.explicitLease ||
            (acceptsLeaseClaimCommand && (phoneLease.waitingForReply || phoneLease.hasPendingHandback))
        guard isNavigationReady, canDrive,
              !firmwareMaintenanceActive, !firmwareMaintenanceReconnectExpected else {
            leaseTimer?.invalidate()
            leaseTimer = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if phoneLease.timedOut(now: now) {
            leaseTimer?.invalidate()
            recoverFromRideApplicationFailure("Ride lease response timed out", failureReason: .leaseLost)
            return
        }
        phoneLease.setDemand(isPhoneNavigationActive || phoneRecording)
        let pending = navigationWriteQueue.containsRide || !pendingRideApplicationDeliveries.isEmpty ||
            (phoneLease.maySendRide && writeWithResponseInFlight)
        if let command = phoneLease.next(now: now, pendingRide: pending) {
            enqueueAuthMessage(command.rawValue)
        }
        if phoneLease.waitingForReply || (phoneLease.explicitLease && phoneLease.maySendRide) {
            if leaseTimer?.isValid != true {
                leaseTimer = Timer.scheduledOnMainActor(
                    withTimeInterval: 1, repeats: true
                ) { [weak self] _ in self?.driveLease() }
            }
        } else {
            leaseTimer?.invalidate()
            leaseTimer = nil
        }
    }

    private func handleLeaseReply(_ message: String) -> Bool {
        if let status = BicinoLinkStatusV1(message) {
            let entry = statusReplies.removeValue(forKey: status.nonce)
            guard entry != nil || status.nonce == "bond" else { return true }
            entry?.reply(status)
            if let entry {
                guard entry.sequence > latestAppliedStatusSequence else { return true }
                latestAppliedStatusSequence = entry.sequence
            }
            linkStatus = status
            if !phoneLease.waitingForReply {
                if status.watchLeads && !phoneLease.maySendRide {
                    setWatchLead(true, observedAt: entry?.sequence)
                } else if entry != nil,
                          !status.watchLeads,
                          watchLeadsRide,
                          !hasActiveConnectedWatchPreparation(for: connectedDeviceID) {
                    releaseObservedWatchLead(observedAt: entry?.sequence)
                }
            }
            return true
        }
        if ["ERROR|bond_encrypted", "ERROR|bond_change_failed", "ERROR|ride_active"].contains(message) {
            let reason = message == "ERROR|ride_active"
                ? String(localized: "Finish the Watch ride before changing this setting.")
                : String(localized: "Check the Music pairing in Bluetooth settings and try again.")
            linkOperationError = reason
            if message == "ERROR|ride_active",
               pendingWatchControllerOperation?.awaitsFirmwareResponse == true {
                failWatchControllerOperation(reason)
            }
            refreshLinkStatus()
            return true
        }
        let command = phoneLease.awaiting
        let result = phoneLease.receive(message, now: ProcessInfo.processInfo.systemUptime)
        switch result {
        case .ignored:
            return message.hasPrefix("LEASE_") || message.hasPrefix("ERROR|lease_")
        case .lost:
            recoverFromRideApplicationFailure("Ride lease lost", failureReason: .leaseLost)
        case .refused:
            setWatchLead(true)
            if !phoneLease.explicitLease {
                leaseTimer?.invalidate()
                leaseTimer = nil
            }
            if command == .handback {
                _ = requestWatchDirectRideReconciliation(forExplicitDiscovery: false, requestHandback: true)
            }
        case .accepted:
            let generation = rideTransportStateMachine.generation
            if phoneLease.maySendRide {
                if watchLeadsRide {
                    if connectedWatchYield, let deviceID = watchDirectRidePreparedDeviceID,
                       let preparationID = watchDirectRidePreparationID {
                        endWatchDirectRidePreparation(deviceID: deviceID, preparationID: preparationID,
                                                      exactRelease: true)
                    } else {
                        setWatchLead(false)
                    }
                }
                if !phoneLease.explicitLease {
                    leaseTimer?.invalidate()
                    leaseTimer = nil
                }
                _ = reduceRideTransport(.leaseAccepted(generation: generation, leaseGeneration: 1))
                if let endpoint = navigationWriteEndpoint { flushPendingNavigationWrites(endpoint: endpoint) }
            } else {
                _ = reduceRideTransport(.leaseReleased(generation: generation))
                driveLease()
            }
        }
        return true
    }

    private func queryLinkStatus(prepare: Bool, reply: @escaping (BicinoLinkStatusV1?) -> Void) {
        guard phoneLease.explicitLease, isNavigationReady else { reply(nil); return }
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(15)
        let nonce = (prepare ? "f" : "0") + suffix
        statusQuerySequence &+= 1
        statusReplies[nonce] = PendingStatusReply(sequence: statusQuerySequence, reply: reply)
        enqueueAuthMessage("LINK_STATUS|" + nonce)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.statusReplies.removeValue(forKey: nonce)?.reply(nil)
        }
    }

    func refreshLinkStatus() {
        queryLinkStatus(prepare: false) { _ in }
    }

    enum MusicAction: String {
        case retire = "BOND_RETIRE", cancel = "BOND_CANCEL", erase = "BOND_ERASE"
    }

    func changeMusicBond(_ action: MusicAction) {
        guard musicLifecycle, isNavigationReady, !watchLeadsRide,
              let linkStatus, action != .erase || (linkStatus.bond == .retiring && !linkStatus.encrypted)
        else { return }
        linkOperationError = nil
        enqueueAuthMessage(action.rawValue)
    }

    func freshWatchHandoffFlow(_ request: WatchDirectRidePreparationRequestV1) async -> WatchHandoffFlowV1 {
        guard request.operation == .prepare, request.deviceID == connectedDeviceID,
              phoneLease.explicitLease else { return .disconnect }
        let generation = rideTransportStateMachine.generation
        let status = await withCheckedContinuation { continuation in
            queryLinkStatus(prepare: true) { continuation.resume(returning: $0) }
        }
        guard generation == rideTransportStateMachine.generation,
              request.deviceID == connectedDeviceID else { return .disconnect }
        return .choose(explicit: phoneLease.explicitLease,
                       watchSupportsConnected: request.supportsConnectedYield == true,
                       freshStatus: status)
    }

    private var watchDirectRidePreparedDeviceID: String?
    private var watchDirectRidePreparationID: UUID?
    private var watchDirectRidePreviousAutoReconnect: Bool?
    // Preparation cancels every phone link. A release can be processed before
    // CoreBluetooth reports that cancelled link, so keep its attribution.
    private var watchDirectHandoffDisconnectPeripheralID: UUID?
    private var watchDirectRidePreparationExpiryTimer: Timer?
    private var watchDirectRideReconciliationTimeoutTimer: Timer?
    private var watchDirectRideReleaseTombstones:
        [WatchDirectRideReleaseTombstone] = []
    private var isPhoneNavigationActive = false
    private var lastConnectedPeripheralIdentifier: UUID?
    
    // MARK: - Reconnection with Exponential Backoff (Optimization #14)
    private var reconnectAttempts: Int = 0
    private var baseReconnectDelay: TimeInterval = 1.0 // Start with 1 second
    private var maxReconnectDelay: TimeInterval = 60.0 // Cap at 60 seconds
    private var reconnectTimer: Timer?
    private var rssiTimer: Timer?
    private var navigationFlushRetryTimer: Timer?
    private var mapTransferStatusChunkTransferID: UInt8?
    private var mapTransferStatusChunkCount: UInt8 = 0
    private var mapTransferStatusChunks: [UInt8: Data] = [:]
    private var deviceTransferStatusChunkTransferID: UInt8?
    private var deviceTransferStatusChunkCount: UInt8 = 0
    private var deviceTransferStatusChunks: [UInt8: Data] = [:]
    private var lastLoggedTransferFailureKey: String?
    private var rendererDiagnosticsChunks =
        RendererDiagnosticsChunkReassembler()
    private var deviceGPSOverrideToken: UUID?
#if DEBUG || HOST_TESTING
    private var navigationWriteAcknowledgementCompletions: UInt64 = 0
    private var navigationWriteAcknowledgementErrors: UInt64 = 0
    private var navigationWriteAcknowledgementTimeouts: UInt64 = 0
    private var lastNavigationWriteAcknowledgementMs = 0
    private var maximumNavigationWriteAcknowledgementMs = 0
    private var lastTimedOutWriteID: UInt64?
    private var lastTimedOutSubmissionStage: BLEWriteSubmissionStage?
    private var ignoredATTWriteCallbacks: UInt64 = 0
    private var lastATTWriteTiming: RendererATTWriteTiming?
    private var slowestATTWriteTiming: RendererATTWriteTiming?
#endif
    private enum ATTWriteOwner: Equatable {
        case authentication
        case ride
    }
    private struct PendingATTWrite {
        let writeID: UInt64
        let owner: ATTWriteOwner
        let peripheralID: UUID
        let connectionGeneration: UInt64
        let characteristicUUID: CBUUID
        let label: String
        let writeClass: NavigationWriteClass
        let byteCount: Int
        let startedAtUptime: TimeInterval
        let applicationCommandID: UUID?
#if DEBUG || HOST_TESTING
        var submissionStage: BLEWriteSubmissionStage = .prepared
        var apiEntryAtUptimeMs: UInt64?
        var apiReturnAtUptimeMs: UInt64?
        var delegateEntryAtUptimeMs: UInt64?
#endif
    }
    private var pendingATTWrite: PendingATTWrite?
    private var writeWithResponseInFlight: Bool {
        pendingATTWrite != nil
    }
    private var authWriteInFlight: Bool {
        pendingATTWrite?.owner == .authentication
    }
    private var navigationWriteWithResponseFailureHandler: (() -> Void)?
    private var navigationWriteWithResponseSuccessHandler: (() -> Void)?
    private var navigationWriteResponseTimeoutTimer: Timer?
    private var navigationWriteResponseGeneration: UInt64 = 0
    private var navigationBackpressureStartedAt: Date?
    var transferConnectionEpoch: UInt64 { rideDeliveryConnectionGeneration }
    /// System uptime of the last transport disconnect and connect, for the
    /// transfer manager's link-loss window (which mirrors the firmware's).
    private(set) var transportLinkLostUptime: TimeInterval?
    private var serviceChangeReconnectUptimes: [TimeInterval] = []
    private var serviceChangeReconnectTimer: Timer?
    private var serviceChangeWaitInvalidatedCount = 0
#if canImport(UIKit) && !HOST_TESTING
    private var serviceChangeBackgroundTask = UIBackgroundTaskIdentifier.invalid
#endif
    private(set) var transportLinkConnectedUptime: TimeInterval?

    private var rideDeliveryConnectionGeneration: UInt64 = 0
    private var rideTransportStateMachine = RideBLETransportStateMachineV1(
        role: .ownerPhone
    )
    private var nextRideDeliveryStateGeneration: UInt32 = 0
    private var pendingRideApplicationDeliveries:
        [UUID: PendingRideBLEApplicationDelivery] = [:]
    private struct NavigationClearIntent {
        let id: UUID
        let peripheralID: UUID?
    }
    private var pendingNavigationClear: NavigationClearIntent?
    private var capabilitiesAreProvisional = false
#if HOST_TESTING
    private var navigationClearEndpointForTesting: NavigationWriteEndpoint?
#endif
#if HOST_TESTING
    private var rideApplicationAcknowledgementTimeout: TimeInterval = 5
#else
    private let rideApplicationAcknowledgementTimeout: TimeInterval = 5
#endif
#if HOST_TESTING
    private var navigationWriteResponseTimeout: TimeInterval = 60
#else
    // Five seconds is the documented lower production bound. Critical RCM1
    // writes additionally receive the independent five-second application-ack
    // window and one idempotent logical retry. A missing ATT callback is never
    // blindly retried on the same CoreBluetooth generation because callbacks
    // carry no application write ID.
    private var navigationWriteResponseTimeout: TimeInterval = 5
#endif
    private var rideRecoveryCancellationTimer: Timer?
    private var rideRecoveryCancellationTimeout = RideBLERecoveryPolicyV1.cancellationTimeoutSeconds
    private var restoredPendingConnectionGeneration: UInt64?
    private var replacedStalledCentral = false
    private var cancelledPendingConnectionGeneration: UInt64?
    private var navigationWriteStallRecoveryForTesting: (() -> Void)?
    private var connectionTimeoutTimer: Timer?
    private var connectionTimeoutDuration: TimeInterval = 8.0
    private var systemHeldLinkTimer: Timer?
    private var trustedReconnectScanStartedAtUptime: TimeInterval?
    private var lastSystemHeldLinkCheckAtUptime: TimeInterval?
#if HOST_TESTING
    private var systemHeldLinkCheckIntervalForTesting: TimeInterval?
#endif
    private var linkEndCancelToken: UUID?
    private var pendingScannedConnectionTimeoutTimer: Timer?
    private var authRetryTimer: Timer?
    private var authTimeoutTimer: Timer?
    private var pendingPowerButtonHonkPacket: Data?
    private var powerButtonHonkAttempt = 0
    private var nextPowerButtonHonkRequestID: UInt32 = 1
    private var nextDestinationCatalogTransferID: UInt8 = 1
    private var destinationStatusSequence: UInt64 = 0
    private var powerButtonHonkRetryWorkItem: DispatchWorkItem?
    private var desiredDiagnosticsCaptureBinding: RideDiagnosticsCaptureBinding?
    private var diagnosticsCaptureBindingRetryWorkItem: DispatchWorkItem?
    private var diagnosticsCaptureBindingRetryPending = false
    private var powerButtonHonkRetryScheduler: (TimeInterval, DispatchWorkItem) -> Void = { delay, workItem in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }
    private var powerButtonHonkAckTimeout: TimeInterval = 1.0
    private var powerButtonHonkFailureRetryDelay: TimeInterval = 0.1
    private var hasSentMapProfileForConnection = false
    private var hasSentMapNavigationProfileForConnection = false
    private var hasSentScreenSettingsForConnection = false
    private var hasSentAutomaticDisplayOffForConnection = false
    private var hasSentDisplayInactivityTimeoutsForConnection = false
    private var hasSentFriendMarkerScaleForConnection = false
    /// Last local-time value (setting 41) delivered on this connection.
    private var lastSentLocalTimeSetting: Int32?
    /// Replaceable so host tests can move the phone between zones.
    var localTimeSettingProvider: () -> Int32? = { DeviceLocalTime.settingValue() }
    /// Last device language (setting 42) delivered on this connection.
    private var lastSentDeviceLanguage: RideBLEDeviceLanguageV1?
    /// The app's own language; replaceable for host tests.
    var appLanguageProvider: () -> RideBLEDeviceLanguageV1 = { RideBLEDeviceLanguageV1.app() }
    private var isSendingNegotiatedMapProfiles = false
    private var lastSentPhoneBatteryPercent: Int32?
    private var lastSentPhoneBatteryCharging: Bool?
    private var suppressNextReconnect: Bool = false
    private var hasActiveBLESession: Bool {
        pendingBluetoothRestoration != nil ||
            isConnected || isConnecting || connectedPeripheral != nil
    }

    var hasActiveTransportSession: Bool { hasActiveBLESession }

    var onDestinationRequest: ((DeviceDestinationRequest) -> Void)?
    var onWorkoutStartRequest: (() -> Void)?
    var onRideAutomationFrame: ((RideAutomationFrame) -> Void)?
    var onDestinationCatalogWriteFailure: (() -> Void)?
    var onDeviceGPSOverrideEnded: (() -> Void)?
    
    // MARK: - UserDefaults Keys
    private enum SettingsKeys {
        static let minPolygonSize = "mapSettings.minPolygonSize"
        static let detailLevel = "mapSettings.detailLevel"
        static let routeLineWidth = "mapSettings.routeLineWidth"
        static let streetLineWidth = "mapSettings.streetLineWidth"
        static let legacyStreetLineWidthBoost = "mapSettings.streetLineWidthBoost"
        static let positionMarkerScale = "mapSettings.positionMarkerScale"
        static let mapRotationMode = "mapSettings.mapRotationMode"
        static let resetMapRotationModeToNorthUp = "mapSettings.resetMapRotationModeToNorthUp.v1"
        static let zoomLevel = "mapSettings.zoomLevel"
        static let mapLabelsEnabled = "mapSettings.labelsEnabled"
        static let mapLabelDensity = "mapSettings.labelDensity"
        static let mapLabelLanguageMode = "mapSettings.labelLanguageMode"
        static let mapLabelTextSize = "mapSettings.labelTextSize"
        static let mapLabelOrientation = "mapSettings.labelOrientation"
        static let mapPlusNavigationMinPolygonSize = "mapPlusNavigationSettings.minPolygonSize"
        static let mapPlusNavigationDetailLevel = "mapPlusNavigationSettings.detailLevel"
        static let mapPlusNavigationRouteLineWidth = "mapPlusNavigationSettings.routeLineWidth"
        static let mapPlusNavigationStreetLineWidth = "mapPlusNavigationSettings.streetLineWidth"
        static let legacyMapPlusNavigationStreetLineWidthBoost = "mapPlusNavigationSettings.streetLineWidthBoost"
        static let mapPlusNavigationPositionMarkerScale = "mapPlusNavigationSettings.positionMarkerScale"
        static let mapPlusNavigationZoomLevel = "mapPlusNavigationSettings.zoomLevel"
        static let mapPlusNavigationBirdsEyeViewEnabled = "mapPlusNavigationSettings.birdsEyeViewEnabled"
        static let mapPlusNavigationBirdsEyePerspective = "mapPlusNavigationSettings.birdsEyePerspective"
        static let mapPlusNavigation3DBuildingsEnabled = "mapPlusNavigationSettings.3dBuildingsEnabled"
        static let mapPlusNavigationRotationMode = "mapPlusNavigationSettings.rotationMode"
        static let mapPlusNavigationLabelsEnabled = "mapPlusNavigationSettings.labelsEnabled"
        static let mapPlusNavigationLabelDensity = "mapPlusNavigationSettings.labelDensity"
        static let mapPlusNavigationLabelLanguageMode = "mapPlusNavigationSettings.labelLanguageMode"
        static let mapPlusNavigationLabelTextSize = "mapPlusNavigationSettings.labelTextSize"
        static let mapPlusNavigationLabelOrientation = "mapPlusNavigationSettings.labelOrientation"
        static let mapPlusNavigationShowBuildings = "mapPlusNavigationSettings.showBuildings"
        static let mapPlusNavigationBuildingVisibilityDefaultPending =
            "mapPlusNavigationSettings.buildingVisibilityDefaultPending.v1"
        static let mapPlusNavigationShowGreenSpace = "mapPlusNavigationSettings.showGreenSpace"
        static let mapPlusNavigationShowPaths = "mapPlusNavigationSettings.showPaths"
        static let mapPlusNavigationShowTracks = "mapPlusNavigationSettings.showTracks"
        static let mapPlusNavigationShowMajorRoads = "mapPlusNavigationSettings.showMajorRoads"
        static let mapPlusNavigationShowLocalStreets = "mapPlusNavigationSettings.showLocalStreets"
        static let mapPlusNavigationShowServiceRoads = "mapPlusNavigationSettings.showServiceRoads"
        static let mapPlusNavigationShowWater = "mapPlusNavigationSettings.showWater"
        static let mapPlusNavigationShowRailways = "mapPlusNavigationSettings.showRailways"
        static let mapPlusNavigationShowOtherAreas = "mapPlusNavigationSettings.showOtherAreas"
        static let mapPlusNavigationShowContours = "mapPlusNavigationSettings.showContours"
        static let mapPlusNavigationShowPOIShops = "mapPlusNavigationSettings.showPOIShops"
        static let mapPlusNavigationShowPOIRestaurantsAndCafes =
            "mapPlusNavigationSettings.showPOIRestaurantsAndCafes"
        static let mapPlusNavigationShowPOIPublicToilets =
            "mapPlusNavigationSettings.showPOIPublicToilets"
        static let mapPlusNavigationShowPOIGasStations =
            "mapPlusNavigationSettings.showPOIGasStations"
        static let mapPlusNavigationShowPOIBicycleServices =
            "mapPlusNavigationSettings.showPOIBicycleServices"
        static let mapPlusNavigationProfileMigrated = "mapPlusNavigationSettings.migrated.v1"
        static let recommendedMapDefaultsMigrated = "mapSettings.recommendedDefaults.v2"
        static let streetLabelDefaultsMigrated = "streetLabels.defaults.v1"
        static let tapToSwitchScreens = "deviceSettings.tapToSwitchScreens"
        static let enabledDeviceScreensMask = "deviceSettings.enabledScreensMask"
        static let defaultDeviceScreen = "deviceSettings.defaultScreen"
        static let defaultDeviceScreenMigrated = "deviceSettings.defaultScreen.mapPlusNavigationDefault.v1"
        static let batteryStatusScreenMigrated = "deviceSettings.enabledScreensMask.batteryStatus.v1"
        static let deviceBrightnessPercent = "deviceSettings.brightnessPercent"
        static let automaticDisplayOffEnabled = "deviceSettings.automaticDisplayOffEnabled"
        static let displayDimTimeoutSeconds =
            "deviceSettings.displayDimTimeoutSeconds"
        static let displayOffTimeoutSeconds =
            "deviceSettings.displayOffTimeoutSeconds"
        static let disconnectedSleepTimeoutSeconds = "deviceSettings.disconnectedSleepTimeoutSeconds"
        static let deviceSoundsEnabled = "deviceSettings.deviceSoundsEnabled"
        static let watchControllerIDsByDevice =
            "deviceSettings.watchControllerIDsByDevice.v1"
        static let selectedDeviceSound = "deviceSettings.selectedSound"
        static let deviceSoundVolumePercent = "deviceSettings.soundVolumePercent"
        static let powerButtonHonkEnabled = "deviceSettings.powerButtonHonkEnabled"
        static let showBuildings = "mapSettings.showBuildings"
        static let showGreenSpace = "mapSettings.showGreenSpace"
        static let showPaths = "mapSettings.showPaths"
        static let showTracks = "mapSettings.showTracks"
        static let showMajorRoads = "mapSettings.showMajorRoads"
        static let showLocalStreets = "mapSettings.showLocalStreets"
        static let showServiceRoads = "mapSettings.showServiceRoads"
        static let showWater = "mapSettings.showWater"
        static let showRailways = "mapSettings.showRailways"
        static let showOtherAreas = "mapSettings.showOtherAreas"
        static let showContours = "mapSettings.showContours"
        static let showPOIShops = "mapSettings.showPOIShops"
        static let showPOIRestaurantsAndCafes = "mapSettings.showPOIRestaurantsAndCafes"
        static let showPOIPublicToilets = "mapSettings.showPOIPublicToilets"
        static let showPOIGasStations = "mapSettings.showPOIGasStations"
        static let showPOIBicycleServices = "mapSettings.showPOIBicycleServices"
        static let showRouteOverlay = "mapSettings.showRouteOverlay"
        static let showCurrentPosition = "mapSettings.showCurrentPosition"
        static let legacyShowNature = "mapSettings.showNature"
        static let legacyShowMinorRoads = "mapSettings.showMinorRoads"
        static let lastPeripheralIdentifier = "ble.lastPeripheralIdentifier"
        static let watchDirectRidePreparedDeviceID =
            "ble.watchDirectRidePreparedDeviceID.v1"
        static let watchDirectRidePreviousAutoReconnect =
            "ble.watchDirectRidePreviousAutoReconnect.v1"
        static let watchDirectRidePreparationID =
            "ble.watchDirectRidePreparationID.v1"
        static let watchDirectRidePreparationExpiresAt =
            "ble.watchDirectRidePreparationExpiresAt.v1"
        static let watchDirectRideReleaseTombstones =
            "ble.watchDirectRideReleaseTombstones.v1"
    }

    private struct WatchDirectRideReleaseTombstone: Codable {
        let deviceID: String
        let preparationID: UUID
        let expiresAt: Date
    }
    
    // MARK: - Initialization
    override init() {
        super.init()
        // Travel, a daylight-saving change or a new 12/24-hour style must
        // reach a connected Clock screen without waiting for a reconnect.
        for name in [
            Notification.Name.NSSystemTimeZoneDidChange,
            NSLocale.currentLocaleDidChangeNotification,
        ] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(phoneLocalTimeDidChange(_:)),
                name: name,
                object: nil
            )
        }
#if canImport(UIKit) && !HOST_TESTING
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(phoneLocalTimeDidChange(_:)),
            name: UIApplication.significantTimeChangeNotification,
            object: nil
        )
        UIDevice.current.isBatteryMonitoringEnabled = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(phoneBatteryStatusDidChange(_:)),
            name: UIDevice.batteryLevelDidChangeNotification,
            object: UIDevice.current
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(phoneBatteryStatusDidChange(_:)),
            name: UIDevice.batteryStateDidChangeNotification,
            object: UIDevice.current
        )
#endif
        loadSettings()
        isLoadingSettings = false
        loadLastPeripheralIdentifier()
        migrateLegacyPeripheralIfNeeded()
        refreshKnownDevices()
        restoreWatchDirectRidePreparation()
        updateTrustedPeripheralDescription()
#if canImport(UIKit) && !HOST_TESTING
        // Load the active-device registry before CoreBluetooth can deliver a
        // restoration callback, so an old peripheral can never replace the
        // user's current Bike Computer during app launch.
        centralManager = makeRestorableCentral()
#endif
        log("BLE debug session started")
#if DEBUG
        lastNavigationQueueMetricsUptime = ProcessInfo.processInfo.systemUptime
        let metricsTimer = Timer(
            timeInterval: 10,
            repeats: true
        ) { [weak self] _ in
            self?.logNavigationQueueMetricsInterval()
        }
        RunLoop.main.add(metricsTimer, forMode: .common)
        navigationQueueMetricsTimer = metricsTimer
#endif
    }

    deinit {
        capabilityRecoveryTimer?.invalidate()
        rideRecoveryCancellationTimer?.invalidate()
#if DEBUG
        navigationQueueMetricsTimer?.invalidate()
#endif
        NotificationCenter.default.removeObserver(
            self, name: .NSSystemTimeZoneDidChange, object: nil
        )
        NotificationCenter.default.removeObserver(
            self, name: NSLocale.currentLocaleDidChangeNotification, object: nil
        )
#if canImport(UIKit) && !HOST_TESTING
        NotificationCenter.default.removeObserver(
            self, name: UIApplication.significantTimeChangeNotification, object: nil
        )
        NotificationCenter.default.removeObserver(
            self,
            name: UIDevice.batteryLevelDidChangeNotification,
            object: UIDevice.current
        )
        NotificationCenter.default.removeObserver(
            self,
            name: UIDevice.batteryStateDidChangeNotification,
            object: UIDevice.current
        )
#endif
    }

#if canImport(UIKit) && !HOST_TESTING
    @objc private func phoneBatteryStatusDidChange(_ notification: Notification) {
        sendPhoneBatteryStatus()
    }
#endif
    
    private func loadSettings() {
        let defaults = UserDefaults.standard
        minPolygonSize = defaults.double(forKey: SettingsKeys.minPolygonSize)
        detailLevel = defaults.object(forKey: SettingsKeys.detailLevel) as? Int ?? 2
        routeLineWidth = defaults.object(forKey: SettingsKeys.routeLineWidth) as? Double
            ?? Double(DeviceScreenMapProfile.defaultRouteLineWidth)
        if let storedWidth = defaults.object(forKey: SettingsKeys.streetLineWidth) as? Double {
            streetLineWidth = DeviceBLEProtocol.normalizedStreetWidth(storedWidth)
        } else {
            let legacyBoost = defaults.object(
                forKey: SettingsKeys.legacyStreetLineWidthBoost
            ) as? Double ?? 0
            streetLineWidth = DeviceBLEProtocol.absoluteStreetWidth(
                fromLegacyBoost: legacyBoost
            )
        }
        positionMarkerScale = defaults.object(forKey: SettingsKeys.positionMarkerScale) as? Double ?? 2.0
        if defaults.bool(forKey: SettingsKeys.resetMapRotationModeToNorthUp) {
            mapRotationMode = defaults.object(forKey: SettingsKeys.mapRotationMode) as? Int ?? 0
        } else {
            mapRotationMode = 0
            defaults.set(0, forKey: SettingsKeys.mapRotationMode)
            defaults.set(true, forKey: SettingsKeys.resetMapRotationModeToNorthUp)
        }
        zoomLevel = defaults.object(forKey: SettingsKeys.zoomLevel) as? Int ?? 3
        let shouldMigrateStreetLabelDefaults = !defaults.bool(
            forKey: SettingsKeys.streetLabelDefaultsMigrated
        )
        if shouldMigrateStreetLabelDefaults {
            mapLabelsEnabled = DeviceBLEProtocol.defaultMapStreetLabelsEnabled
            mapLabelDensity = DeviceBLEProtocol.defaultStreetLabelDensity
            mapLabelLanguageMode = DeviceBLEProtocol.defaultStreetLabelLanguageMode
            mapLabelTextSize = DeviceBLEProtocol.defaultStreetLabelTextSize
            mapLabelOrientation = DeviceBLEProtocol.defaultStreetLabelOrientation
            mapPlusNavigationLabelsEnabled =
                DeviceBLEProtocol.defaultMapPlusNavigationStreetLabelsEnabled
            mapPlusNavigationLabelDensity = DeviceBLEProtocol.defaultStreetLabelDensity
            mapPlusNavigationLabelLanguageMode = DeviceBLEProtocol.defaultStreetLabelLanguageMode
            mapPlusNavigationLabelTextSize = DeviceBLEProtocol.defaultStreetLabelTextSize
            mapPlusNavigationLabelOrientation = DeviceBLEProtocol.defaultStreetLabelOrientation
            defaults.set(true, forKey: SettingsKeys.streetLabelDefaultsMigrated)
        } else {
            mapLabelsEnabled = defaults.object(
                forKey: SettingsKeys.mapLabelsEnabled
            ) as? Bool ?? DeviceBLEProtocol.defaultMapStreetLabelsEnabled
            mapLabelDensity = DeviceBLEProtocol.normalizedStreetLabelDensity(
                defaults.object(forKey: SettingsKeys.mapLabelDensity) as? Int
                    ?? DeviceBLEProtocol.defaultStreetLabelDensity
            )
            mapLabelLanguageMode = min(max(
                defaults.object(forKey: SettingsKeys.mapLabelLanguageMode) as? Int
                    ?? DeviceBLEProtocol.defaultStreetLabelLanguageMode,
                0
            ), 2)
            mapLabelTextSize = min(max(
                defaults.object(forKey: SettingsKeys.mapLabelTextSize) as? Int
                    ?? DeviceBLEProtocol.defaultStreetLabelTextSize,
                0
            ), 2)
            mapLabelOrientation = min(max(
                defaults.object(forKey: SettingsKeys.mapLabelOrientation) as? Int
                    ?? DeviceBLEProtocol.defaultStreetLabelOrientation,
                0
            ), 1)
            mapPlusNavigationLabelsEnabled = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationLabelsEnabled
            ) as? Bool ?? DeviceBLEProtocol.defaultMapPlusNavigationStreetLabelsEnabled
            mapPlusNavigationLabelDensity = DeviceBLEProtocol.normalizedStreetLabelDensity(
                defaults.object(
                    forKey: SettingsKeys.mapPlusNavigationLabelDensity
                ) as? Int ?? DeviceBLEProtocol.defaultStreetLabelDensity
            )
            mapPlusNavigationLabelLanguageMode = min(max(
                defaults.object(
                    forKey: SettingsKeys.mapPlusNavigationLabelLanguageMode
                ) as? Int ?? DeviceBLEProtocol.defaultStreetLabelLanguageMode,
                0
            ), 2)
            mapPlusNavigationLabelTextSize = min(max(
                defaults.object(
                    forKey: SettingsKeys.mapPlusNavigationLabelTextSize
                ) as? Int ?? DeviceBLEProtocol.defaultStreetLabelTextSize,
                0
            ), 2)
            mapPlusNavigationLabelOrientation = min(max(
                defaults.object(
                    forKey: SettingsKeys.mapPlusNavigationLabelOrientation
                ) as? Int ?? DeviceBLEProtocol.defaultStreetLabelOrientation,
                0
            ), 1)
        }
        tapToSwitchScreens = defaults.object(forKey: SettingsKeys.tapToSwitchScreens) as? Bool ?? false
        friendMarkerScale = FriendMarkerScale.load(from: defaults)
        var storedScreensMask = defaults.object(forKey: SettingsKeys.enabledDeviceScreensMask) as? Int
            ?? DeviceScreen.defaultScreensMask
        if !defaults.bool(forKey: SettingsKeys.batteryStatusScreenMigrated) {
            storedScreensMask |= DeviceScreen.batteryStatus.bit
            defaults.set(storedScreensMask, forKey: SettingsKeys.enabledDeviceScreensMask)
            defaults.set(true, forKey: SettingsKeys.batteryStatusScreenMigrated)
        }
        enabledDeviceScreensMask = DeviceScreen.normalizedMask(storedScreensMask)
        let storedDefaultScreen = defaults.object(forKey: SettingsKeys.defaultDeviceScreen) as? Int
        let shouldMigrateDefaultScreen = !defaults.bool(forKey: SettingsKeys.defaultDeviceScreenMigrated)
        let rawDefaultScreen = shouldMigrateDefaultScreen && storedDefaultScreen == DeviceScreen.map.rawValue
            ? DeviceScreen.mapPlusNavigation.rawValue
            : storedDefaultScreen ?? DeviceScreen.mapPlusNavigation.rawValue
        defaultDeviceScreen = DeviceScreen.fallbackDefault(
            for: rawDefaultScreen,
            mask: enabledDeviceScreensMask
        )
        if shouldMigrateDefaultScreen {
            defaults.set(defaultDeviceScreen.rawValue, forKey: SettingsKeys.defaultDeviceScreen)
            defaults.set(true, forKey: SettingsKeys.defaultDeviceScreenMigrated)
        }
        deviceBrightnessPercent = DeviceBLEProtocol.normalizedBrightnessPercent(
            defaults.object(forKey: SettingsKeys.deviceBrightnessPercent) as? Double ?? 100
        )
        automaticDisplayOffEnabled = defaults.object(
            forKey: SettingsKeys.automaticDisplayOffEnabled
        ) as? Bool ?? true
        displayDimTimeout = DisplayDimTimeout.normalized(
            rawValue: defaults.object(
                forKey: SettingsKeys.displayDimTimeoutSeconds
            ) as? Int ?? DeviceBLEProtocol.defaultDisplayDimAfterSeconds
        )
        displayOffTimeout = DisplayOffTimeout.normalized(
            rawValue: defaults.object(
                forKey: SettingsKeys.displayOffTimeoutSeconds
            ) as? Int ?? DeviceBLEProtocol.defaultDisplayOffAfterSeconds
        )
        if displayOffTimeout.rawValue < displayDimTimeout.rawValue + 5 {
            displayDimTimeout = .fifteenSeconds
            displayOffTimeout = .fortyFiveSeconds
        }
        disconnectedSleepTimeout = DisconnectedSleepTimeout.normalized(
            rawValue: defaults.object(forKey: SettingsKeys.disconnectedSleepTimeoutSeconds) as? Int ?? DisconnectedSleepTimeout.twoMinutes.rawValue
        )
        deviceSoundsEnabled = defaults.object(
            forKey: SettingsKeys.deviceSoundsEnabled
        ) as? Bool ?? false
        let storedSoundID = defaults.object(forKey: SettingsKeys.selectedDeviceSound) as? Int
            ?? Int(DeviceSound.defaultSelection.rawValue)
        let restoredSound = UInt8(exactly: storedSoundID)
            .flatMap(DeviceSound.init(rawValue:))
            ?? .defaultSelection
        selectedDeviceSound = DeviceSound.selectable(restoredSound)
        let storedSoundVolume = defaults.object(forKey: SettingsKeys.deviceSoundVolumePercent) as? Double
            ?? DeviceSound.defaultVolumePercent
        deviceSoundVolumePercent = DeviceSound.normalizedVolumePercent(storedSoundVolume)
        isPowerButtonHonkEnabled = defaults.object(
            forKey: SettingsKeys.powerButtonHonkEnabled
        ) as? Bool ?? false
        showBuildings = defaults.object(forKey: SettingsKeys.showBuildings) as? Bool ?? true
        let legacyNature = defaults.object(forKey: SettingsKeys.legacyShowNature) as? Bool ?? true
        let legacyMinorRoads = defaults.object(forKey: SettingsKeys.legacyShowMinorRoads) as? Bool ?? true
        showGreenSpace = defaults.object(forKey: SettingsKeys.showGreenSpace) as? Bool ?? legacyNature
        showPaths = defaults.object(forKey: SettingsKeys.showPaths) as? Bool ?? legacyMinorRoads
        showTracks = defaults.object(forKey: SettingsKeys.showTracks) as? Bool ?? showPaths
        showMajorRoads = defaults.object(forKey: SettingsKeys.showMajorRoads) as? Bool ?? true
        showLocalStreets = defaults.object(forKey: SettingsKeys.showLocalStreets) as? Bool ?? true
        showServiceRoads = defaults.object(forKey: SettingsKeys.showServiceRoads) as? Bool ?? showLocalStreets
        showWater = defaults.object(forKey: SettingsKeys.showWater) as? Bool ?? legacyNature
        showRailways = defaults.object(forKey: SettingsKeys.showRailways) as? Bool ?? true
        showOtherAreas = defaults.object(forKey: SettingsKeys.showOtherAreas) as? Bool ?? true
        showContours = defaults.object(forKey: SettingsKeys.showContours) as? Bool ?? false
        showPOIShops = defaults.object(forKey: SettingsKeys.showPOIShops) as? Bool ?? true
        showPOIRestaurantsAndCafes = defaults.object(
            forKey: SettingsKeys.showPOIRestaurantsAndCafes
        ) as? Bool ?? true
        showPOIPublicToilets = defaults.object(
            forKey: SettingsKeys.showPOIPublicToilets
        ) as? Bool ?? true
        showPOIGasStations = defaults.object(
            forKey: SettingsKeys.showPOIGasStations
        ) as? Bool ?? true
        showPOIBicycleServices = defaults.object(
            forKey: SettingsKeys.showPOIBicycleServices
        ) as? Bool ?? true
        let persistedMapProfileKeys = [
            SettingsKeys.minPolygonSize,
            SettingsKeys.detailLevel,
            SettingsKeys.routeLineWidth,
            SettingsKeys.streetLineWidth,
            SettingsKeys.legacyStreetLineWidthBoost,
            SettingsKeys.positionMarkerScale,
            SettingsKeys.zoomLevel,
            SettingsKeys.showBuildings,
            SettingsKeys.showGreenSpace,
            SettingsKeys.showPaths,
            SettingsKeys.showTracks,
            SettingsKeys.showMajorRoads,
            SettingsKeys.showLocalStreets,
            SettingsKeys.showServiceRoads,
            SettingsKeys.showWater,
            SettingsKeys.showRailways,
            SettingsKeys.showOtherAreas
        ]
        let hasPersistedMapProfile = persistedMapProfileKeys.contains {
            defaults.object(forKey: $0) != nil
        }
        let shouldMigrateMapPlusNavigationProfile = !defaults.bool(
            forKey: SettingsKeys.mapPlusNavigationProfileMigrated
        )
        if let pendingDefault = defaults.object(
            forKey: SettingsKeys.mapPlusNavigationBuildingVisibilityDefaultPending
        ) as? Bool {
            shouldApply3DBuildingVisibilityDefault = pendingDefault
        } else {
            shouldApply3DBuildingVisibilityDefault =
                !hasPersistedMapProfile &&
                defaults.object(
                    forKey: SettingsKeys.mapPlusNavigationShowBuildings
                ) == nil
            defaults.set(
                shouldApply3DBuildingVisibilityDefault,
                forKey: SettingsKeys.mapPlusNavigationBuildingVisibilityDefaultPending
            )
        }
        if shouldMigrateMapPlusNavigationProfile && hasPersistedMapProfile {
            mapPlusNavigationMinPolygonSize = minPolygonSize
            mapPlusNavigationDetailLevel = detailLevel
            mapPlusNavigationRouteLineWidth = routeLineWidth
            mapPlusNavigationStreetLineWidth = streetLineWidth
            mapPlusNavigationPositionMarkerScale = positionMarkerScale
            mapPlusNavigationZoomLevel = zoomLevel
            mapPlusNavigationShowBuildings = showBuildings
            mapPlusNavigationShowGreenSpace = showGreenSpace
            mapPlusNavigationShowPaths = showPaths
            mapPlusNavigationShowTracks = showTracks
            mapPlusNavigationShowMajorRoads = showMajorRoads
            mapPlusNavigationShowLocalStreets = showLocalStreets
            mapPlusNavigationShowServiceRoads = showServiceRoads
            mapPlusNavigationShowWater = showWater
            mapPlusNavigationShowRailways = showRailways
            mapPlusNavigationShowOtherAreas = showOtherAreas
            mapPlusNavigationShowContours = showContours
        } else if !shouldMigrateMapPlusNavigationProfile {
            mapPlusNavigationMinPolygonSize = defaults.double(
                forKey: SettingsKeys.mapPlusNavigationMinPolygonSize
            )
            mapPlusNavigationDetailLevel = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationDetailLevel
            ) as? Int ?? MapPlusNavigationDefaults.detailLevel
            mapPlusNavigationRouteLineWidth = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationRouteLineWidth
            ) as? Double ?? MapPlusNavigationDefaults.routeLineWidth
            if let storedWidth = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationStreetLineWidth
            ) as? Double {
                mapPlusNavigationStreetLineWidth = DeviceBLEProtocol.normalizedStreetWidth(
                    storedWidth
                )
            } else if let legacyBoost = defaults.object(
                forKey: SettingsKeys.legacyMapPlusNavigationStreetLineWidthBoost
            ) as? Double {
                mapPlusNavigationStreetLineWidth = DeviceBLEProtocol.absoluteStreetWidth(
                    fromLegacyBoost: legacyBoost
                )
            } else {
                mapPlusNavigationStreetLineWidth = MapPlusNavigationDefaults.streetLineWidth
            }
            mapPlusNavigationPositionMarkerScale = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationPositionMarkerScale
            ) as? Double ?? MapPlusNavigationDefaults.positionMarkerScale
            mapPlusNavigationZoomLevel = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationZoomLevel
            ) as? Int ?? MapPlusNavigationDefaults.zoomLevel
            mapPlusNavigationShowBuildings = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowBuildings
            ) as? Bool ?? MapPlusNavigationDefaults.showBuildings
            mapPlusNavigationShowGreenSpace = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowGreenSpace
            ) as? Bool ?? MapPlusNavigationDefaults.showGreenSpace
            mapPlusNavigationShowPaths = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowPaths
            ) as? Bool ?? MapPlusNavigationDefaults.showPaths
            mapPlusNavigationShowTracks = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowTracks
            ) as? Bool ?? MapPlusNavigationDefaults.showTracks
            mapPlusNavigationShowMajorRoads = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowMajorRoads
            ) as? Bool ?? MapPlusNavigationDefaults.showMajorRoads
            mapPlusNavigationShowLocalStreets = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowLocalStreets
            ) as? Bool ?? MapPlusNavigationDefaults.showLocalStreets
            mapPlusNavigationShowServiceRoads = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowServiceRoads
            ) as? Bool ?? MapPlusNavigationDefaults.showServiceRoads
            mapPlusNavigationShowWater = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowWater
            ) as? Bool ?? MapPlusNavigationDefaults.showWater
            mapPlusNavigationShowRailways = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowRailways
            ) as? Bool ?? MapPlusNavigationDefaults.showRailways
            mapPlusNavigationShowOtherAreas = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowOtherAreas
            ) as? Bool ?? MapPlusNavigationDefaults.showOtherAreas
            mapPlusNavigationShowContours = defaults.object(
                forKey: SettingsKeys.mapPlusNavigationShowContours
            ) as? Bool ?? MapPlusNavigationDefaults.showContours
        }
        mapPlusNavigationShowPOIShops = defaults.object(
            forKey: SettingsKeys.mapPlusNavigationShowPOIShops
        ) as? Bool ?? false
        mapPlusNavigationShowPOIRestaurantsAndCafes = defaults.object(
            forKey: SettingsKeys.mapPlusNavigationShowPOIRestaurantsAndCafes
        ) as? Bool ?? false
        mapPlusNavigationShowPOIPublicToilets = defaults.object(
            forKey: SettingsKeys.mapPlusNavigationShowPOIPublicToilets
        ) as? Bool ?? false
        mapPlusNavigationShowPOIGasStations = defaults.object(
            forKey: SettingsKeys.mapPlusNavigationShowPOIGasStations
        ) as? Bool ?? false
        mapPlusNavigationShowPOIBicycleServices = defaults.object(
            forKey: SettingsKeys.mapPlusNavigationShowPOIBicycleServices
        ) as? Bool ?? false
        mapPlusNavigationBirdsEyeViewEnabled = defaults.object(
            forKey: SettingsKeys.mapPlusNavigationBirdsEyeViewEnabled
        ) as? Bool ?? true
        mapPlusNavigationBirdsEyePerspective = .normalized(
            rawValue: defaults.object(
                forKey: SettingsKeys.mapPlusNavigationBirdsEyePerspective
            ) as? Int ?? MapNavigationBirdsEyePerspective.standard.rawValue
        )
        mapPlusNavigation3DBuildingsEnabled = defaults.object(
            forKey: SettingsKeys.mapPlusNavigation3DBuildingsEnabled
        ) as? Bool ?? true
        mapPlusNavigationRotationMode = defaults.object(
            forKey: SettingsKeys.mapPlusNavigationRotationMode
        ) as? Int == 0 ? 0 : 1
        let shouldMigrateRecommendedDefaults = !defaults.bool(
            forKey: SettingsKeys.recommendedMapDefaultsMigrated
        )
        if shouldMigrateRecommendedDefaults {
            if detailLevel == 2,
               routeLineWidth == 4,
               streetLineWidth == 4,
               positionMarkerScale == 2,
               zoomLevel == 2 {
                zoomLevel = 3
            }
            if mapPlusNavigationDetailLevel == 0,
               mapPlusNavigationRouteLineWidth == 4,
               mapPlusNavigationStreetLineWidth == 4,
               mapPlusNavigationPositionMarkerScale == 2,
               mapPlusNavigationZoomLevel == 2,
               !mapPlusNavigationShowBuildings,
               mapPlusNavigationShowGreenSpace,
               !mapPlusNavigationShowPaths,
               !mapPlusNavigationShowTracks,
               mapPlusNavigationShowMajorRoads,
               mapPlusNavigationShowLocalStreets,
               !mapPlusNavigationShowServiceRoads,
               mapPlusNavigationShowWater,
               !mapPlusNavigationShowRailways,
               !mapPlusNavigationShowOtherAreas {
                mapPlusNavigationRouteLineWidth = MapPlusNavigationDefaults.routeLineWidth
                mapPlusNavigationZoomLevel = 3
                mapPlusNavigationShowGreenSpace = false
            }
            defaults.set(true, forKey: SettingsKeys.recommendedMapDefaultsMigrated)
        }
        showRouteOverlay = defaults.object(forKey: SettingsKeys.showRouteOverlay) as? Bool ?? true
        showCurrentPosition = defaults.object(forKey: SettingsKeys.showCurrentPosition) as? Bool ?? true
        if shouldMigrateMapPlusNavigationProfile ||
            shouldMigrateStreetLabelDefaults ||
            shouldMigrateRecommendedDefaults ||
            defaults.object(forKey: SettingsKeys.streetLineWidth) == nil ||
            defaults.object(forKey: SettingsKeys.mapPlusNavigationStreetLineWidth) == nil {
            defaults.set(true, forKey: SettingsKeys.mapPlusNavigationProfileMigrated)
            saveSettings()
        }
    }

    private func loadLastPeripheralIdentifier() {
        guard let uuidString = UserDefaults.standard.string(forKey: SettingsKeys.lastPeripheralIdentifier) else { return }
        lastConnectedPeripheralIdentifier = UUID(uuidString: uuidString)
        updateTrustedPeripheralDescription()
    }

    private func migrateLegacyPeripheralIfNeeded() {
        guard deviceRegistry.devices.isEmpty,
              let identifier = lastConnectedPeripheralIdentifier else { return }
        let legacy = KnownBikeComputerDevice(
            deviceID: "legacy:\(identifier.uuidString.lowercased())",
            peripheralIdentifier: identifier,
            name: DeviceOwnershipProtocol.defaultDeviceName,
            lastConnectedAt: .distantPast,
            isLegacy: true
        )
        deviceRegistry.upsert(legacy, makeActive: true)
    }

    private func refreshKnownDevices() {
        knownDevices = deviceRegistry.devices
        hasEverConnectedBikeComputer =
            deviceRegistry.hasEverConnectedBikeComputer
        observedIdentityMismatchDeviceIDs.formIntersection(
            Set(knownDevices.map(\.deviceID))
        )
        activeDeviceID = deviceRegistry.activeDeviceID
        if let activeDeviceID,
           let active = knownDevices.first(where: { $0.deviceID == activeDeviceID }) {
            lastConnectedPeripheralIdentifier = active.peripheralIdentifier
            UserDefaults.standard.set(
                active.peripheralIdentifier.uuidString,
                forKey: SettingsKeys.lastPeripheralIdentifier
            )
        } else if knownDevices.isEmpty {
            lastConnectedPeripheralIdentifier = nil
            UserDefaults.standard.removeObject(forKey: SettingsKeys.lastPeripheralIdentifier)
        }
        updateTrustedPeripheralDescription()
    }

    func hasObservedIdentityMismatch(for device: KnownBikeComputerDevice) -> Bool {
        observedIdentityMismatchDeviceIDs.contains(device.deviceID)
    }
    
    func saveSettings() {
        let defaults = UserDefaults.standard
        defaults.set(minPolygonSize, forKey: SettingsKeys.minPolygonSize)
        defaults.set(detailLevel, forKey: SettingsKeys.detailLevel)
        defaults.set(routeLineWidth, forKey: SettingsKeys.routeLineWidth)
        defaults.set(streetLineWidth, forKey: SettingsKeys.streetLineWidth)
        defaults.set(positionMarkerScale, forKey: SettingsKeys.positionMarkerScale)
        defaults.set(mapRotationMode, forKey: SettingsKeys.mapRotationMode)
        defaults.set(zoomLevel, forKey: SettingsKeys.zoomLevel)
        defaults.set(mapLabelsEnabled, forKey: SettingsKeys.mapLabelsEnabled)
        defaults.set(mapLabelDensity, forKey: SettingsKeys.mapLabelDensity)
        defaults.set(mapLabelLanguageMode, forKey: SettingsKeys.mapLabelLanguageMode)
        defaults.set(mapLabelTextSize, forKey: SettingsKeys.mapLabelTextSize)
        defaults.set(mapLabelOrientation, forKey: SettingsKeys.mapLabelOrientation)
        defaults.set(mapPlusNavigationMinPolygonSize, forKey: SettingsKeys.mapPlusNavigationMinPolygonSize)
        defaults.set(mapPlusNavigationDetailLevel, forKey: SettingsKeys.mapPlusNavigationDetailLevel)
        defaults.set(mapPlusNavigationRouteLineWidth, forKey: SettingsKeys.mapPlusNavigationRouteLineWidth)
        defaults.set(mapPlusNavigationStreetLineWidth, forKey: SettingsKeys.mapPlusNavigationStreetLineWidth)
        defaults.set(mapPlusNavigationPositionMarkerScale, forKey: SettingsKeys.mapPlusNavigationPositionMarkerScale)
        defaults.set(mapPlusNavigationZoomLevel, forKey: SettingsKeys.mapPlusNavigationZoomLevel)
        defaults.set(mapPlusNavigationBirdsEyeViewEnabled, forKey: SettingsKeys.mapPlusNavigationBirdsEyeViewEnabled)
        defaults.set(mapPlusNavigationBirdsEyePerspective.rawValue, forKey: SettingsKeys.mapPlusNavigationBirdsEyePerspective)
        defaults.set(mapPlusNavigation3DBuildingsEnabled, forKey: SettingsKeys.mapPlusNavigation3DBuildingsEnabled)
        defaults.set(mapPlusNavigationRotationMode, forKey: SettingsKeys.mapPlusNavigationRotationMode)
        defaults.set(mapPlusNavigationLabelsEnabled, forKey: SettingsKeys.mapPlusNavigationLabelsEnabled)
        defaults.set(mapPlusNavigationLabelDensity, forKey: SettingsKeys.mapPlusNavigationLabelDensity)
        defaults.set(mapPlusNavigationLabelLanguageMode, forKey: SettingsKeys.mapPlusNavigationLabelLanguageMode)
        defaults.set(mapPlusNavigationLabelTextSize, forKey: SettingsKeys.mapPlusNavigationLabelTextSize)
        defaults.set(mapPlusNavigationLabelOrientation, forKey: SettingsKeys.mapPlusNavigationLabelOrientation)
        defaults.set(tapToSwitchScreens, forKey: SettingsKeys.tapToSwitchScreens)
        defaults.set(friendMarkerScale.rawValue, forKey: FriendMarkerScale.defaultsKey)
        enabledDeviceScreensMask = DeviceScreen.normalizedMask(enabledDeviceScreensMask)
        defaultDeviceScreen = DeviceScreen.fallbackDefault(
            for: defaultDeviceScreen.rawValue,
            mask: enabledDeviceScreensMask
        )
        defaults.set(enabledDeviceScreensMask, forKey: SettingsKeys.enabledDeviceScreensMask)
        defaults.set(defaultDeviceScreen.rawValue, forKey: SettingsKeys.defaultDeviceScreen)
        deviceBrightnessPercent = DeviceBLEProtocol.normalizedBrightnessPercent(
            deviceBrightnessPercent
        )
        defaults.set(deviceBrightnessPercent, forKey: SettingsKeys.deviceBrightnessPercent)
        defaults.set(automaticDisplayOffEnabled, forKey: SettingsKeys.automaticDisplayOffEnabled)
        defaults.set(displayDimTimeout.rawValue,
                     forKey: SettingsKeys.displayDimTimeoutSeconds)
        defaults.set(displayOffTimeout.rawValue,
                     forKey: SettingsKeys.displayOffTimeoutSeconds)
        defaults.set(disconnectedSleepTimeout.rawValue, forKey: SettingsKeys.disconnectedSleepTimeoutSeconds)
        defaults.set(deviceSoundsEnabled, forKey: SettingsKeys.deviceSoundsEnabled)
        defaults.set(Int(selectedDeviceSound.rawValue), forKey: SettingsKeys.selectedDeviceSound)
        deviceSoundVolumePercent = DeviceSound.normalizedVolumePercent(deviceSoundVolumePercent)
        defaults.set(deviceSoundVolumePercent, forKey: SettingsKeys.deviceSoundVolumePercent)
        defaults.set(isPowerButtonHonkEnabled, forKey: SettingsKeys.powerButtonHonkEnabled)
        defaults.set(showBuildings, forKey: SettingsKeys.showBuildings)
        defaults.set(showGreenSpace, forKey: SettingsKeys.showGreenSpace)
        defaults.set(showPaths, forKey: SettingsKeys.showPaths)
        defaults.set(showTracks, forKey: SettingsKeys.showTracks)
        defaults.set(showMajorRoads, forKey: SettingsKeys.showMajorRoads)
        defaults.set(showLocalStreets, forKey: SettingsKeys.showLocalStreets)
        defaults.set(showServiceRoads, forKey: SettingsKeys.showServiceRoads)
        defaults.set(showWater, forKey: SettingsKeys.showWater)
        defaults.set(showRailways, forKey: SettingsKeys.showRailways)
        defaults.set(showOtherAreas, forKey: SettingsKeys.showOtherAreas)
        defaults.set(showContours, forKey: SettingsKeys.showContours)
        defaults.set(showPOIShops, forKey: SettingsKeys.showPOIShops)
        defaults.set(showPOIRestaurantsAndCafes,
                     forKey: SettingsKeys.showPOIRestaurantsAndCafes)
        defaults.set(showPOIPublicToilets,
                     forKey: SettingsKeys.showPOIPublicToilets)
        defaults.set(showPOIGasStations, forKey: SettingsKeys.showPOIGasStations)
        defaults.set(showPOIBicycleServices,
                     forKey: SettingsKeys.showPOIBicycleServices)
        defaults.set(mapPlusNavigationShowBuildings, forKey: SettingsKeys.mapPlusNavigationShowBuildings)
        defaults.set(mapPlusNavigationShowGreenSpace, forKey: SettingsKeys.mapPlusNavigationShowGreenSpace)
        defaults.set(mapPlusNavigationShowPaths, forKey: SettingsKeys.mapPlusNavigationShowPaths)
        defaults.set(mapPlusNavigationShowTracks, forKey: SettingsKeys.mapPlusNavigationShowTracks)
        defaults.set(mapPlusNavigationShowMajorRoads, forKey: SettingsKeys.mapPlusNavigationShowMajorRoads)
        defaults.set(mapPlusNavigationShowLocalStreets, forKey: SettingsKeys.mapPlusNavigationShowLocalStreets)
        defaults.set(mapPlusNavigationShowServiceRoads, forKey: SettingsKeys.mapPlusNavigationShowServiceRoads)
        defaults.set(mapPlusNavigationShowWater, forKey: SettingsKeys.mapPlusNavigationShowWater)
        defaults.set(mapPlusNavigationShowRailways, forKey: SettingsKeys.mapPlusNavigationShowRailways)
        defaults.set(mapPlusNavigationShowOtherAreas, forKey: SettingsKeys.mapPlusNavigationShowOtherAreas)
        defaults.set(mapPlusNavigationShowContours, forKey: SettingsKeys.mapPlusNavigationShowContours)
        defaults.set(mapPlusNavigationShowPOIShops,
                     forKey: SettingsKeys.mapPlusNavigationShowPOIShops)
        defaults.set(mapPlusNavigationShowPOIRestaurantsAndCafes,
                     forKey: SettingsKeys.mapPlusNavigationShowPOIRestaurantsAndCafes)
        defaults.set(mapPlusNavigationShowPOIPublicToilets,
                     forKey: SettingsKeys.mapPlusNavigationShowPOIPublicToilets)
        defaults.set(mapPlusNavigationShowPOIGasStations,
                     forKey: SettingsKeys.mapPlusNavigationShowPOIGasStations)
        defaults.set(mapPlusNavigationShowPOIBicycleServices,
                     forKey: SettingsKeys.mapPlusNavigationShowPOIBicycleServices)
        defaults.set(true, forKey: SettingsKeys.mapPlusNavigationProfileMigrated)
        defaults.set(showRouteOverlay, forKey: SettingsKeys.showRouteOverlay)
        defaults.set(showCurrentPosition, forKey: SettingsKeys.showCurrentPosition)
    }
    
    // MARK: - Public Methods

    private var hasScanDriver: Bool {
#if HOST_TESTING && !BLUETOOTH_RESTORATION_ADAPTER_TESTING
        scanDriverForTesting != nil
#else
        centralManager != nil
#endif
    }

    private var isScanDriverPoweredOn: Bool {
#if HOST_TESTING && !BLUETOOTH_RESTORATION_ADAPTER_TESTING
        scanDriverForTesting?.isPoweredOn == true
#else
        centralManager != nil && centralManager.state == .poweredOn
#endif
    }

    private var isScanDriverScanning: Bool {
#if HOST_TESTING && !BLUETOOTH_RESTORATION_ADAPTER_TESTING
        scanDriverForTesting?.isScanning == true
#else
        centralManager != nil && centralManager.isScanning
#endif
    }

    private func startScanDriver(
        serviceUUIDs: [CBUUID],
        allowsDuplicates: Bool
    ) {
#if HOST_TESTING && !BLUETOOTH_RESTORATION_ADAPTER_TESTING
        scanDriverForTesting?.start(
            serviceUUIDs: serviceUUIDs,
            allowsDuplicates: allowsDuplicates
        )
#else
        centralManager.scanForPeripherals(
            withServices: serviceUUIDs,
            options: [
                CBCentralManagerScanOptionAllowDuplicatesKey:
                    allowsDuplicates
            ]
        )
#endif
    }

    private func stopScanDriver() {
#if HOST_TESTING && !BLUETOOTH_RESTORATION_ADAPTER_TESTING
        scanDriverForTesting?.stop()
#else
        if centralManager?.state == .poweredOn {
            centralManager.stopScan()
        }
#endif
    }

#if HOST_TESTING
    func installScanDriverForTesting(
        _ driver: BLEScanDriverForTesting,
        knownDevices: [KnownBikeComputerDevice] = [],
        trustedPeripheralIdentifier: UUID? = nil,
        shouldAutoReconnect: Bool = false,
        isExclusiveOperationActive: Bool = false
    ) {
        pendingScanStartWorkItem?.cancel()
        pendingScanStartWorkItem = nil
        scanDriverForTesting = driver
        self.knownDevices = knownDevices
        lastConnectedPeripheralIdentifier = trustedPeripheralIdentifier
        autoReconnect = shouldAutoReconnect
        watchDirectRidePreparedDeviceID = isExclusiveOperationActive
            ? knownDevices.first?.deviceID ?? "host-test-device"
            : nil
        watchDirectRidePreparationID = isExclusiveOperationActive
            ? UUID(uuidString: "DDDDDDDD-EEEE-FFFF-AAAA-BBBBBBBBBBBB")
            : nil
        isApplicationActive = false
        isOpportunisticDiscoverySuppressed = false
        explicitDiscoveryRequested = false
        isExplicitDiscoveryPausedForCandidate = false
        isUnknownDeviceDiscoverySuspended = false
        pendingScannedConnectionIdentifier = nil
        isScanning = false
        isDiscoveringDevices = false
        currentScanPurpose = .none
        cancelSystemHeldLinkCheck()
        activeDiscoveryGeneration = nil
        unknownScanObservationGate.end()
        centralStateDescription = driver.isPoweredOn
            ? "powered on"
            : "powered off"
    }

    func setBluetoothPoweredOnForTesting(_ isPoweredOn: Bool) {
        guard let scanDriverForTesting else { return }
        scanDriverForTesting.isPoweredOn = isPoweredOn
        handleCentralStateChange(isPoweredOn ? .poweredOn : .poweredOff)
    }

    var currentCentralForTesting: CBCentralManager { centralManager }

    func installCentralManagerForTesting(_ central: CBCentralManager) {
        centralManager = central
    }

    func setFirmwareBootCheckpointForTesting(
        normalReady: Bool,
        maintenance: Bool = false,
        otaState: String = "valid"
    ) {
        firmwareBootNormalReady = normalReady
        firmwareBootMaintenance = maintenance
        firmwareOTAState = otaState
    }

    func installNearbyCandidateForTesting(
        _ candidate: DiscoveredBikeComputerDevice,
        isPresented: Bool
    ) {
        stopPhysicalScan(reason: "test nearby candidate sealed")
        nearbyBicinoCandidate = candidate
        isNearbyBicinoCandidatePresented = isPresented
        isOpportunisticDiscoverySuppressed = true
    }

    func installPausedExplicitDiscoveryFailureForTesting(
        error: String,
        status: String
    ) {
        stopPhysicalScan(reason: "test explicit candidate selected")
        explicitDiscoveryRequested = true
        isExplicitDiscoveryPausedForCandidate = true
        isPairingMode = true
        pairingError = error
        pairingStatusMessage = status
    }

    func installExplicitDisconnectHandoffForTesting() {
        explicitDiscoveryRequested = true
        isExplicitDiscoveryPausedForCandidate = false
        autoReconnect = false
        ownershipLifecycle.beginDiscovery()
        pairingStatusMessage = "Disconnecting before searching nearby…"
    }

    func installConnectionAttemptForTesting() {
        stopPhysicalScan(reason: "test connection attempt starting")
        isConnecting = true
    }

    func completeExplicitDisconnectHandoffForTesting() {
        _ = resumeExplicitDiscoveryAfterTransportEnded(
            reason: "test explicit disconnect handoff completed"
        )
    }
#endif
    
    /// Compatibility entry point for callers that want the manager to resolve
    /// the one currently eligible scan. Scan ownership lives in
    /// `reconcileScanning`, never in the caller.
    func startScanning() {
        reconcileScanning(reason: "scan requested")
    }

    /// Stop the active radio scan without granting another scan owner.
    func stopScanning() {
        stopPhysicalScan(reason: "stop requested")
    }

    func setApplicationActive(_ isActive: Bool) {
        guard isApplicationActive != isActive else {
            if isActive {
                _ = reconcileCancelledPendingConnectionIfDisconnected(
                    reason: "application activity reaffirmed"
                )
            }
            reconcileScanning(reason: "application activity reaffirmed")
            if isActive {
                checkOrScheduleSystemHeldLinkIfNeeded()
            }
            return
        }
        isApplicationActive = isActive
        if isActive {
            _ = reconcileCancelledPendingConnectionIfDisconnected(
                reason: "application became active"
            )
        }
        if isConnecting, pendingPairingSession == nil,
           rideTransportStateMachine.phase == .connecting,
           let peripheral = connectedPeripheral,
           peripheral.state == .connecting || peripheral.state == .disconnected {
            updateConnectionTimeout(for: peripheral)
        }
        if isActive {
            let isContinuingOpportunisticPairing =
                NearbyBicinoPresentationPolicy
                    .shouldRetainCandidateDuringConnection(
                        discoveryOrigin: pairingDiscoveryOrigin,
                        hasPendingPairingSession:
                            pendingPairingSession != nil
                    )
            isOpportunisticDiscoverySuppressed =
                isContinuingOpportunisticPairing
            if !isContinuingOpportunisticPairing {
                nearbyBicinoCandidate = nil
                isNearbyBicinoCandidatePresented = false
                opportunisticCandidateExpiryTimer?.invalidate()
                opportunisticCandidateExpiryTimer = nil
            }
            if isPureExplicitDiscoveryPhase {
                autoReconnect = false
                refreshPureExplicitDiscoveryPresentation()
            }
            if watchDirectRidePreparedDeviceID != nil {
                _ = requestWatchDirectRideReconciliation(
                    forExplicitDiscovery: false
                )
            } else if isConnected,
                      phoneLease.explicitLease,
                      watchLeadsRide,
                      !phoneLease.waitingForReply {
                refreshLinkStatus()
            }
        } else {
            let isSuspendingExplicitDiscovery =
                explicitDiscoveryRequested && pendingPairingSession == nil
            if pendingScannedConnectionIdentifier != nil {
                interruptPendingPairing(
                    String(localized: "Pairing paused when Bicino moved to the background. Try again while the app is open.")
                )
            } else if pendingPairingSession == nil &&
                        !isSuspendingExplicitDiscovery {
                ownershipLifecycle.interrupt()
                isPairingMode = false
            }
            if isSuspendingExplicitDiscovery &&
                explicitDiscoveryRequested {
                // Keep the user's explicit Settings request authoritative while
                // iOS backgrounds the app. Unknown-device scanning remains
                // foreground-only, and trusted reconnect must not steal the
                // transport before the screen can resume.
                autoReconnect = false
            }
            clearUnknownDiscoveryState(
                keepingCandidate: NearbyBicinoPresentationPolicy
                    .shouldRetainCandidateDuringConnection(
                        discoveryOrigin: pairingDiscoveryOrigin,
                        hasPendingPairingSession:
                            pendingPairingSession != nil
                    )
            )
            isOpportunisticDiscoverySuppressed = true
        }
        reconcileScanning(
            reason: isActive ? "application became active" :
                "application entered background"
        )
        if isActive {
            checkOrScheduleSystemHeldLinkIfNeeded()
        }
    }

    func setOpportunisticDiscoveryEnabled(_ isEnabled: Bool) {
        guard isOpportunisticDiscoveryEnabled != isEnabled else { return }
        isOpportunisticDiscoveryEnabled = isEnabled
        if !isEnabled {
            clearUnknownDiscoveryState()
        }
        reconcileScanning(
            reason: isEnabled
                ? "opportunistic discovery enabled"
                : "opportunistic discovery disabled"
        )
    }

    /// Temporarily yields unknown-device scanning to another foreground BLE
    /// enrollment flow without discarding an explicit Bike Computer request.
    /// Trusted reconnect is unaffected because it does not discover new devices.
    func setUnknownDeviceDiscoverySuspended(_ isSuspended: Bool) {
        guard isUnknownDeviceDiscoverySuspended != isSuspended else { return }
        isUnknownDeviceDiscoverySuspended = isSuspended
        if isSuspended {
            clearUnknownDiscoveryState(
                releasingUnpresentedCandidateSuppression: true
            )
        }
        refreshPureExplicitDiscoveryPresentation()
        reconcileScanning(
            reason: isSuspended
                ? "unknown-device discovery yielded to another enrollment"
                : "unknown-device discovery enrollment yield ended"
        )
    }

    func dismissNearbyBicinoCandidate(peripheralIdentifier: UUID) {
        endNearbyBicinoCandidate(
            peripheralIdentifier: peripheralIdentifier,
            reason: .dismissed
        )
    }

    private func expireNearbyBicinoCandidate(peripheralIdentifier: UUID) {
        endNearbyBicinoCandidate(
            peripheralIdentifier: peripheralIdentifier,
            reason: .expiredBeforePresentation
        )
    }

    private func endNearbyBicinoCandidate(
        peripheralIdentifier: UUID,
        reason: NearbyBicinoCandidateEndReason
    ) {
        guard nearbyBicinoCandidate?.peripheralIdentifier ==
                peripheralIdentifier else { return }
        nearbyBicinoCandidate = nil
        isNearbyBicinoCandidatePresented = false
        isOpportunisticDiscoverySuppressed =
            NearbyBicinoCandidateLifecyclePolicy
                .suppressesFurtherDiscovery(after: reason)
        opportunisticCandidateExpiryTimer?.invalidate()
        opportunisticCandidateExpiryTimer = nil
        clearUnknownDiscoveryState(keepingCandidate: false)
        pairingStatusMessage = nil
        reconcileScanning(
            reason: reason == .dismissed
                ? "nearby setup dismissed"
                : "unpresented nearby candidate expired"
        )
    }

    func markNearbyBicinoCandidatePresented(
        peripheralIdentifier: UUID
    ) {
        guard nearbyBicinoCandidate?.peripheralIdentifier ==
                peripheralIdentifier else { return }
        isNearbyBicinoCandidatePresented = true
        opportunisticCandidateExpiryTimer?.invalidate()
        opportunisticCandidateExpiryTimer = nil
    }

    func nearbyCandidate(
        peripheralIdentifier: UUID
    ) -> DiscoveredBikeComputerDevice? {
        guard nearbyBicinoCandidate?.peripheralIdentifier ==
                peripheralIdentifier else { return nil }
        return nearbyBicinoCandidate
    }

    private func resolvedScanPurpose() -> BLEScanPurpose {
        BLEScanLifecyclePolicy.purpose(
            for: BLEScanContext(
                isApplicationActive: isApplicationActive,
                isBluetoothPoweredOn: isScanDriverPoweredOn,
                hasActiveBLESession: hasActiveBLESession,
                knownDeviceCount: knownDevices.count,
                trustedPeripheralIdentifier:
                    lastConnectedPeripheralIdentifier,
                shouldReconnectTrustedPeripheral: autoReconnect,
                explicitDiscoveryRequested:
                    explicitDiscoveryRequested &&
                    !isExplicitDiscoveryPausedForCandidate &&
                    !isUnknownDeviceDiscoverySuspended,
                selectedPeripheralIdentifier:
                    pendingScannedConnectionIdentifier,
                isUnknownDiscoverySuppressed:
                    !isOpportunisticDiscoveryEnabled ||
                    isOpportunisticDiscoverySuppressed ||
                    isUnknownDeviceDiscoverySuspended,
                isExclusiveOperationActive:
                    exclusiveWatchHandoff ||
                    deviceOperationDeviceID != nil
            )
        )
    }

    private var isPureExplicitDiscoveryPhase: Bool {
        explicitDiscoveryRequested &&
            !isExplicitDiscoveryPausedForCandidate &&
            pendingPairingSession == nil &&
            pendingPairingMaterial == nil &&
            pairingPrompt == nil &&
            pendingScannedConnectionIdentifier == nil &&
            !hasActiveBLESession
    }

    private func refreshPureExplicitDiscoveryPresentation() {
        guard isPureExplicitDiscoveryPhase else { return }
        pairingStatusMessage = nil
        if !isApplicationActive || isUnknownDeviceDiscoverySuspended {
            pairingError = nil
        } else if exclusiveWatchHandoff {
            pairingError = nil
            pairingStatusMessage =
                String(localized: "Waiting for Apple Watch to release this Bicino…")
        } else if !isScanDriverPoweredOn {
            pairingError = String(localized: "Turn on Bluetooth to add a Bicino.")
        } else {
            pairingError = nil
            pairingStatusMessage = String(localized: "Looking for a Bicino nearby…")
        }
    }

    @discardableResult
    private func resumeExplicitDiscoveryAfterTransportEnded(
        reason: String
    ) -> Bool {
        guard explicitDiscoveryRequested,
              pendingPairingSession == nil,
              isApplicationActive else { return false }
        refreshPureExplicitDiscoveryPresentation()
        reconcileScanning(reason: reason)
        return true
    }

    private func reconcileScanning(reason: String) {
        guard hasScanDriver else { return }
        let desiredPurpose = resolvedScanPurpose()

        if pendingScanStartWorkItem != nil,
           currentScanPurpose == desiredPurpose {
            return
        }
        if isScanning, isScanDriverScanning,
           currentScanPurpose == desiredPurpose {
            return
        }
        if isScanning || pendingScanStartWorkItem != nil ||
            isScanDriverScanning {
            let previousPurpose = currentScanPurpose.logDescription
            stopPhysicalScan(
                reason: "purpose transition \(previousPurpose) -> " +
                    "\(desiredPurpose.logDescription): \(reason)"
            )
        }

        currentScanPurpose = desiredPurpose
        isDiscoveringDevices = desiredPurpose.discoversUnknownDevices
        guard desiredPurpose != .none else {
            log("BLE scan purpose resolved to none: \(reason)")
            return
        }

        let callbackDrainDelay = desiredPurpose.discoversUnknownDevices
            ? BLEScanCallbackDrainPolicy.delay(
                after: lastPhysicalScanStoppedAt
            )
            : 0
        guard callbackDrainDelay > 0 else {
            startPhysicalScan(purpose: desiredPurpose, reason: reason)
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingScanStartWorkItem = nil
            guard self.currentScanPurpose == desiredPurpose,
                  self.resolvedScanPurpose() == desiredPurpose else {
                self.reconcileScanning(
                    reason: "scan purpose changed during callback drain"
                )
                return
            }
            self.startPhysicalScan(purpose: desiredPurpose, reason: reason)
        }
        pendingScanStartWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + callbackDrainDelay,
            execute: workItem
        )
        log(
            "BLE scan pending for \(desiredPurpose.logDescription) " +
            "while prior callbacks drain: \(reason)"
        )
    }

    private func startPhysicalScan(
        purpose: BLEScanPurpose,
        reason: String
    ) {
        guard isScanDriverPoweredOn,
              !hasActiveBLESession,
              currentScanPurpose == purpose,
              resolvedScanPurpose() == purpose else {
            reconcileScanning(reason: "scan start preconditions changed")
            return
        }

        if purpose.discoversUnknownDevices {
            discoveryGeneration &+= 1
            activeDiscoveryGeneration = discoveryGeneration
            unknownScanObservationGate.begin(
                generation: discoveryGeneration
            )
            if purpose == .opportunisticDiscovery {
                opportunisticObservations.removeAll()
            }
            startDiscoveryFreshnessTimer()
        } else {
            activeDiscoveryGeneration = nil
            unknownScanObservationGate.end()
            discoveryFreshnessTimer?.invalidate()
            discoveryFreshnessTimer = nil
        }

        isScanning = true
        startScanDriver(
            serviceUUIDs: [serviceUUID],
            allowsDuplicates: purpose.allowsDuplicateAdvertisements
        )
        log("BLE scan started for \(purpose.logDescription): \(reason)")
        if case .trustedReconnect = purpose {
            let now = ProcessInfo.processInfo.systemUptime
            trustedReconnectScanStartedAtUptime = now
            lastSystemHeldLinkCheckAtUptime = now
            scheduleSystemHeldLinkCheck()
        } else {
            cancelSystemHeldLinkCheck()
        }
    }

    private func systemHeldLinkCheckDelay() -> TimeInterval {
#if HOST_TESTING
        if let override = systemHeldLinkCheckIntervalForTesting {
            return override
        }
#endif
        return BLESystemHeldLinkPolicy.checkDelay(
            reconnectAttempts: reconnectAttempts
        )
    }

    private func cancelSystemHeldLinkCheck() {
        systemHeldLinkTimer?.invalidate()
        systemHeldLinkTimer = nil
        trustedReconnectScanStartedAtUptime = nil
        lastSystemHeldLinkCheckAtUptime = nil
    }

    /// `BLESystemHeldLinkPolicy`: a trusted reconnect that sees no
    /// advertisement checks whether iOS itself still holds the link, and keeps
    /// checking on a bounded cadence while the trusted reconnect scan remains
    /// active so a sleeping bonded Bicino that later connects at the system
    /// level is still adopted.
    private func scheduleSystemHeldLinkCheck() {
        guard systemHeldLinkTimer == nil,
              isScanning,
              isScanDriverPoweredOn,
              !exclusiveWatchHandoff,
              !hasActiveBLESession,
              case .trustedReconnect = currentScanPurpose else { return }
        let delay = systemHeldLinkCheckDelay()
        systemHeldLinkTimer = Timer.scheduledOnMainActor(
            withTimeInterval: delay,
            repeats: false
        ) { [weak self] _ in
            guard let self else { return }
            self.systemHeldLinkTimer = nil
            self.connectToSystemHeldLinkIfNeeded()
        }
    }

    private func checkOrScheduleSystemHeldLinkIfNeeded() {
        guard isScanning,
              isScanDriverPoweredOn,
              !exclusiveWatchHandoff,
              !hasActiveBLESession,
              case .trustedReconnect = currentScanPurpose else { return }
        let referenceUptime = lastSystemHeldLinkCheckAtUptime ?? trustedReconnectScanStartedAtUptime
        if let referenceUptime,
           ProcessInfo.processInfo.systemUptime - referenceUptime >= systemHeldLinkCheckDelay() {
            systemHeldLinkTimer?.invalidate()
            systemHeldLinkTimer = nil
            connectToSystemHeldLinkIfNeeded()
        } else {
            scheduleSystemHeldLinkCheck()
        }
    }

    /// `BLELinkEndPolicy`: ask the Bicino to end a signed-in link before
    /// letting go of it, then cancel once it has had time to.
    private func endLinkThenCancel(_ peripheral: CBPeripheral) {
        guard phoneLease.explicitLease, peripheral.state == .connected,
              connectedPeripheral?.identifier == peripheral.identifier,
              authenticatedWriteSession != nil,
              authCharacteristic != nil else {
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }
        enqueueAuthMessage(BLELinkEndPolicy.command)
        let token = UUID()
        linkEndCancelToken = token
        _ = Timer.scheduledOnMainActor(
            withTimeInterval: BLELinkEndPolicy.cancelDelay,
            repeats: false
        ) { [weak self] _ in
            guard let self, self.linkEndCancelToken == token else { return }
            self.linkEndCancelToken = nil
            if peripheral.state != .disconnected {
                self.centralManager.cancelPeripheralConnection(peripheral)
            }
        }
    }

    private func connectToSystemHeldLinkIfNeeded() {
        guard !exclusiveWatchHandoff,
              isScanDriverPoweredOn,
              isScanning,
              !hasActiveBLESession,
              rideTransportStateMachine.phase == .idle,
              case .trustedReconnect(let trustedIdentifier) = currentScanPurpose,
              resolvedScanPurpose() == .trustedReconnect(trustedIdentifier),
              trustedIdentifier == lastConnectedPeripheralIdentifier,
              !locallyForgottenPeripheralIdentifiers.contains(trustedIdentifier) else {
            cancelSystemHeldLinkCheck()
            return
        }
        lastSystemHeldLinkCheckAtUptime = ProcessInfo.processInfo.systemUptime
#if !HOST_TESTING || BLUETOOTH_RESTORATION_ADAPTER_TESTING
        guard let central = centralManager else { return }
        let held = central.retrieveConnectedPeripherals(withServices: [serviceUUID])
        guard BLESystemHeldLinkPolicy.shouldConnect(
            trustedIdentifier: trustedIdentifier,
            systemConnectedIdentifiers: held.map(\.identifier),
            hasActiveSession: hasActiveBLESession,
            reconnectsAutomatically: autoReconnect
        ), let peripheral = held.first(where: {
            $0.identifier == trustedIdentifier
        }) else {
            scheduleSystemHeldLinkCheck()
            return
        }
        log("iOS still holds the link to \(peripheral.name ?? "the Bicino"); connecting so it ends the old session")
        if restoredSessionAwaitingAdvertisement == peripheral.identifier {
            restoredSessionAwaitingAdvertisement = nil
        }
        connectToPeripheral(peripheral)
#else
        scheduleSystemHeldLinkCheck()
#endif
    }

    private func stopPhysicalScan(reason: String) {
        pendingScanStartWorkItem?.cancel()
        pendingScanStartWorkItem = nil
        cancelSystemHeldLinkCheck()
        let hadPhysicalScan = isScanning ||
            isScanDriverScanning
        stopScanDriver()
        if hadPhysicalScan {
            lastPhysicalScanStoppedAt = Date()
        }
        isScanning = false
        currentScanPurpose = .none
        isDiscoveringDevices = false
        activeDiscoveryGeneration = nil
        unknownScanObservationGate.end()
        discoveryFreshnessTimer?.invalidate()
        discoveryFreshnessTimer = nil
        opportunisticSelectionTimer?.invalidate()
        opportunisticSelectionTimer = nil
        log("BLE scan stopped: \(reason)")
    }

    private func clearUnknownDiscoveryState(
        keepingCandidate: Bool = false,
        releasingUnpresentedCandidateSuppression: Bool = false
    ) {
        let shouldReleaseCandidateSuppression =
            releasingUnpresentedCandidateSuppression &&
            nearbyBicinoCandidate != nil &&
            !isNearbyBicinoCandidatePresented
        discoveryFreshnessTimer?.invalidate()
        discoveryFreshnessTimer = nil
        opportunisticSelectionTimer?.invalidate()
        opportunisticSelectionTimer = nil
        opportunisticObservations.removeAll()
        discoveredDevices = []
        discoveredPeripherals = [:]
        if !keepingCandidate {
            opportunisticCandidateExpiryTimer?.invalidate()
            opportunisticCandidateExpiryTimer = nil
            nearbyBicinoCandidate = nil
            isNearbyBicinoCandidatePresented = false
        }
        if shouldReleaseCandidateSuppression {
            isOpportunisticDiscoverySuppressed = false
        }
    }
    
    /// Disconnect from current peripheral
    func disconnect() {
        guard let peripheral = connectedPeripheral else { return }
        
        autoReconnect = false
        pendingConnectionAfterDisconnect = nil
        stopMonitoringRSSI()
        if reconcileCancelledPendingConnectionIfDisconnected(
            reason: "explicit disconnect",
            resumeAutomaticPolicy: false
        ) {
            log("Disconnecting from peripheral")
            return
        }
        beginPendingConnectionCancellationRecovery()
        endLinkThenCancel(peripheral)
        log("Disconnecting from peripheral")
    }

    /// Phone navigation needs the single Bicino link. Starting it after this
    /// phone yielded to a Watch-direct ride asks that ride to hand the link
    /// back; the yield stays until the Watch's exact release arrives.
    func setPhoneNavigationActive(_ active: Bool) {
        guard isPhoneNavigationActive != active else { return }
        isPhoneNavigationActive = active
        driveLease()
        guard active else { return }
        _ = requestWatchDirectRideReconciliation(forExplicitDiscovery: false)
    }

    /// `phoneRecordingBlocksHandoff` is this iPhone's own unfinished or
    /// unrecovered recording. Both it and navigation keep the Bicino under the
    /// code every Watch build knows; the response names which one holds it.
    func handleWatchDirectRidePreparationRequest(
        _ request: WatchDirectRidePreparationRequestV1,
        flow: WatchHandoffFlowV1 = .disconnect,
        phoneNavigationActive: Bool,
        phoneRecordingBlocksHandoff: Bool = false
    ) -> WatchDirectRidePreparationResponseV1 {
        switch request.operation {
        case .release:
            rememberReleasedWatchDirectRidePreparation(request)
            clearLegacyWatchLeadPersistence(for: request.deviceID)
            if WatchDirectRidePreparationPolicyV1.releaseMatches(
                preparedDeviceID: watchDirectRidePreparedDeviceID,
                preparedPreparationID: watchDirectRidePreparationID,
                request: request
            ) {
                endWatchDirectRidePreparation(
                    deviceID: request.deviceID,
                    preparationID: request.preparationID,
                    exactRelease: true
                )
            }
            return WatchDirectRidePreparationResponseV1(
                requestID: request.requestID,
                accepted: true
            )
        case .prepare:
            if request.deviceID == activeDeviceID,
               wasWatchDirectRidePreparationReleased(request) {
                // WCSession's durable release and interactive prepare use
                // different delivery paths. A release may therefore arrive
                // first; its tombstone makes the delayed prepare a safe no-op.
                return WatchDirectRidePreparationResponseV1(
                    requestID: request.requestID,
                    accepted: true
                )
            }
            let rejection = WatchDirectRidePreparationPolicyV1.rejection(
                requestedDeviceID: request.deviceID,
                selectedDeviceID: activeDeviceID,
                phoneNavigationActive: phoneNavigationActive,
                phoneRecordingBlocksHandoff: phoneRecordingBlocksHandoff,
                transferActive: mapTransferModeEnabled ||
                    !deviceTransferMode.isEmpty,
                administrationActive:
                    deviceOperationDeviceID != nil ||
                    pendingWatchControllerOperation != nil ||
                    pendingPairingSession != nil ||
                    explicitDiscoveryRequested || isPairingMode
            )
            if let rejection {
                return WatchDirectRidePreparationResponseV1(
                    requestID: request.requestID,
                    accepted: false,
                    errorCode: rejection.code,
                    phoneActivity: rejection.phoneActivity
                )
            }

            let connected = flow == .connected && phoneLease.explicitLease
            beginWatchDirectRidePreparation(
                deviceID: request.deviceID,
                preparationID: request.preparationID,
                connected: connected
            )
            return WatchDirectRidePreparationResponseV1(
                requestID: request.requestID,
                accepted: true,
                connectedYield: connected
            )
        }
    }

    private func beginWatchDirectRidePreparation(
        deviceID: String,
        preparationID: UUID,
        connected: Bool
    ) {
        if watchDirectRidePreparedDeviceID == nil {
            watchDirectRidePreviousAutoReconnect = autoReconnect
        }
        watchDirectRidePreparedDeviceID = deviceID
        connectedWatchYield = connected
        UserDefaults.standard.set(connected, forKey: "ble.connectedWatchYield.v1")
        if connected {
            watchDirectRidePreparationID = preparationID
            persistWatchDirectRidePreparation(deviceID: deviceID, preparationID: preparationID)
            setWatchLead(true)
            driveLease()
            return
        }
        watchDirectRidePreparationID = preparationID
        watchDirectRideReconciliationTimeoutTimer?.invalidate()
        watchDirectRideReconciliationTimeoutTimer = nil
        autoReconnect = false
        resetReconnectionState()
        pendingConnectionAfterDisconnect = nil
        pendingScannedConnectionIdentifier = nil
        explicitDiscoveryRequested = false
        isExplicitDiscoveryPausedForCandidate = false
        isOpportunisticDiscoverySuppressed = true
        clearUnknownDiscoveryState()
        stopPhysicalScan(reason: "Apple Watch direct ride handoff")
        persistWatchDirectRidePreparation(
            deviceID: deviceID,
            preparationID: preparationID
        )
        if let peripheral = connectedPeripheral {
            stopMonitoringRSSI()
            if reconcileCancelledPendingConnectionIfDisconnected(
                reason: "Apple Watch direct ride handoff",
                resumeAutomaticPolicy: false
            ) {
                log("Yielding BLE connection to Apple Watch direct ride")
                return
            }
            beginPendingConnectionCancellationRecovery()
            endLinkThenCancel(peripheral)
            log("Yielding BLE connection to Apple Watch direct ride")
        }
    }

    private func endWatchDirectRidePreparation(
        deviceID: String,
        preparationID: UUID,
        exactRelease: Bool = false
    ) {
        guard watchDirectRidePreparedDeviceID == deviceID,
              watchDirectRidePreparationID == preparationID else { return }
        let remainedConnected = connectedWatchYield
        if !remainedConnected {
            watchDirectHandoffDisconnectPeripheralID = connectedPeripheral?.identifier
        }
        let shouldReconnect = watchDirectRidePreviousAutoReconnect ?? true
        clearWatchDirectRidePreparationPersistence(for: deviceID)
        watchDirectRideReconciliationTimeoutTimer?.invalidate()
        watchDirectRideReconciliationTimeoutTimer = nil
        watchDirectRidePreparedDeviceID = nil
        watchDirectRidePreparationID = nil
        watchDirectRidePreviousAutoReconnect = nil
        connectedWatchYield = false
        autoReconnect = shouldReconnect
        refreshPureExplicitDiscoveryPresentation()
        if remainedConnected {
            if exactRelease {
                let alreadyLeading = phoneLease.maySendRide
                phoneLease.exactWatchRelease()
                setWatchLead(false)
                if !alreadyLeading {
                    if phoneLease.explicitLease {
                        driveLease()
                    } else if isConnected, phoneLease.negotiated {
                        _ = reduceRideTransport(.leaseAccepted(
                            generation: rideTransportStateMachine.generation,
                            leaseGeneration: 1
                        ))
                        if let endpoint = navigationWriteEndpoint {
                            flushPendingNavigationWrites(endpoint: endpoint)
                        }
                    }
                }
            } else {
                releaseObservedWatchLead(refreshStatus: true)
            }
            if isConnected { return }
        } else if watchLeadsRide && connectedDeviceID == deviceID {
            releaseObservedWatchLead(refreshStatus: true)
        }
        _ = reconcileCancelledPendingConnectionIfDisconnected(
            reason: "Apple Watch direct ride released",
            resumeAutomaticPolicy: false
        )
        if explicitDiscoveryRequested {
            resetReconnectionState()
            reconcileScanning(reason: "Apple Watch direct ride released")
            return
        }
        guard shouldReconnect else { return }
        resetReconnectionState()
        reconcileScanning(reason: "Apple Watch direct ride released")
        resumeAutoReconnectIfNeeded()
    }

    private func persistWatchDirectRidePreparation(
        deviceID: String,
        preparationID: UUID
    ) {
        let defaults = UserDefaults.standard
        let expiresAt = Date().addingTimeInterval(24 * 60 * 60)
        defaults.set(
            deviceID,
            forKey: SettingsKeys.watchDirectRidePreparedDeviceID
        )
        defaults.set(
            preparationID.uuidString,
            forKey: SettingsKeys.watchDirectRidePreparationID
        )
        defaults.set(
            watchDirectRidePreviousAutoReconnect ?? true,
            forKey: SettingsKeys.watchDirectRidePreviousAutoReconnect
        )
        defaults.set(
            expiresAt,
            forKey: SettingsKeys.watchDirectRidePreparationExpiresAt
        )
        scheduleWatchDirectRidePreparationExpiry(
            deviceID: deviceID,
            preparationID: preparationID,
            expiresAt: expiresAt
        )
    }

    private func restoreWatchDirectRidePreparation() {
        let defaults = UserDefaults.standard
        restoreWatchDirectRideReleaseTombstones(from: defaults)
        guard let deviceID = defaults.string(
                forKey: SettingsKeys.watchDirectRidePreparedDeviceID
              ),
              deviceID == activeDeviceID,
              let preparationIDRaw = defaults.string(
                forKey: SettingsKeys.watchDirectRidePreparationID
              ),
              let preparationID = UUID(uuidString: preparationIDRaw),
              let expiresAt = defaults.object(
                forKey: SettingsKeys.watchDirectRidePreparationExpiresAt
              ) as? Date,
              expiresAt > Date() else {
            clearWatchDirectRidePreparationPersistence()
            return
        }
        watchDirectRidePreparedDeviceID = deviceID
        watchDirectRidePreparationID = preparationID
        watchDirectRidePreviousAutoReconnect = defaults.object(
            forKey: SettingsKeys.watchDirectRidePreviousAutoReconnect
        ) as? Bool ?? true
        connectedWatchYield = defaults.bool(forKey: "ble.connectedWatchYield.v1")
        autoReconnect = connectedWatchYield && (watchDirectRidePreviousAutoReconnect ?? true)
        scheduleWatchDirectRidePreparationExpiry(
            deviceID: deviceID,
            preparationID: preparationID,
            expiresAt: expiresAt
        )
    }

    private func scheduleWatchDirectRidePreparationExpiry(
        deviceID: String,
        preparationID: UUID,
        expiresAt: Date
    ) {
        watchDirectRidePreparationExpiryTimer?.invalidate()
        let interval = max(expiresAt.timeIntervalSinceNow, 0.1)
        watchDirectRidePreparationExpiryTimer = Timer.scheduledOnMainActor(
            withTimeInterval: interval,
            repeats: false
        ) { [weak self] _ in
            self?.endWatchDirectRidePreparation(
                deviceID: deviceID,
                preparationID: preparationID
            )
        }
    }

    private func clearWatchDirectRidePreparationPersistence(
        for deviceID: String? = nil
    ) {
        let defaults = UserDefaults.standard
        let storedDeviceID = deviceID ?? defaults.string(
            forKey: SettingsKeys.watchDirectRidePreparedDeviceID
        )
        clearLegacyWatchLeadPersistence(for: storedDeviceID)
        defaults.removeObject(forKey: "ble.connectedWatchYield.v1")
        watchDirectRidePreparationExpiryTimer?.invalidate()
        watchDirectRidePreparationExpiryTimer = nil
        defaults.removeObject(
            forKey: SettingsKeys.watchDirectRidePreparedDeviceID
        )
        defaults.removeObject(
            forKey: SettingsKeys.watchDirectRidePreparationID
        )
        defaults.removeObject(
            forKey: SettingsKeys.watchDirectRidePreviousAutoReconnect
        )
        defaults.removeObject(
            forKey: SettingsKeys.watchDirectRidePreparationExpiresAt
        )
    }

    @discardableResult
    private func requestWatchDirectRideReconciliation(
        forExplicitDiscovery: Bool, requestHandback: Bool = false
    ) -> Bool {
        guard let deviceID = watchDirectRidePreparedDeviceID,
              let preparationID = watchDirectRidePreparationID else {
            return false
        }
        // Whatever prompted the request, active phone navigation needs the
        // link back now rather than when the Watch ride ends.
        guard let request = try?
                WatchDirectRideReconciliationRequestV1(
                    preparationID: preparationID,
                    deviceID: deviceID,
                    purpose: (isPhoneNavigationActive || requestHandback)
                        ? .phoneNavigation : .releaseWhenIdle
                ) else {
            pairingStatusMessage = nil
            pairingError =
                String(localized: "Apple Watch handoff state is invalid. Open Bicino on Apple Watch, then try again.")
            return true
        }
#if HOST_TESTING
        watchDirectRideReconciliationRequestForTesting = request
#endif
        watchConnectivityCoordinator?
            .queueWatchDirectRideReconciliation(request)
        if forExplicitDiscovery {
            watchDirectRideReconciliationTimeoutTimer?.invalidate()
            watchDirectRideReconciliationTimeoutTimer =
                Timer.scheduledOnMainActor(
                    withTimeInterval:
                        WatchDirectRideReconciliationPolicyV1
                            .phoneWaitTimeoutSeconds,
                    repeats: false
                ) { [weak self] _ in
                    guard let self,
                          self.explicitDiscoveryRequested,
                          self.watchDirectRidePreparedDeviceID ==
                            request.deviceID,
                          self.watchDirectRidePreparationID ==
                            request.preparationID else { return }
                    self.watchDirectRideReconciliationTimeoutTimer = nil
                    self.pairingStatusMessage = nil
                    self.pairingError =
                        String(localized: "Apple Watch still owns this Bicino. End any active ride, or open the app on Apple Watch, then try again.")
                    self.log(
                        "Explicit discovery is waiting for Apple Watch direct ride release"
                    )
                }
        }
        if request.purpose == .phoneNavigation {
            log("Requested Apple Watch direct ride handback for iPhone navigation")
            diagnosticsRecorder?.record(
                category: .ble,
                event: "watch_direct_handback_requested",
                fields: ["reason": "phone_navigation"]
            )
        } else {
            log(
                forExplicitDiscovery
                    ? "Requested Apple Watch direct ride reconciliation for discovery"
                    : "Requested Apple Watch direct ride reconciliation on foreground"
            )
        }
        return true
    }

    private func rememberReleasedWatchDirectRidePreparation(
        _ request: WatchDirectRidePreparationRequestV1
    ) {
        pruneWatchDirectRideReleaseTombstones()
        watchDirectRideReleaseTombstones.removeAll {
            $0.deviceID == request.deviceID &&
                $0.preparationID == request.preparationID
        }
        watchDirectRideReleaseTombstones.append(.init(
            deviceID: request.deviceID,
            preparationID: request.preparationID,
            expiresAt: Date().addingTimeInterval(24 * 60 * 60)
        ))
        if watchDirectRideReleaseTombstones.count > 16 {
            watchDirectRideReleaseTombstones.removeFirst(
                watchDirectRideReleaseTombstones.count - 16
            )
        }
        persistWatchDirectRideReleaseTombstones()
    }

    private func wasWatchDirectRidePreparationReleased(
        _ request: WatchDirectRidePreparationRequestV1
    ) -> Bool {
        pruneWatchDirectRideReleaseTombstones()
        return watchDirectRideReleaseTombstones.contains {
            $0.deviceID == request.deviceID &&
                $0.preparationID == request.preparationID
        }
    }

    private func restoreWatchDirectRideReleaseTombstones(
        from defaults: UserDefaults
    ) {
        guard let data = defaults.data(
            forKey: SettingsKeys.watchDirectRideReleaseTombstones
        ), let decoded = try? PropertyListDecoder().decode(
            [WatchDirectRideReleaseTombstone].self,
            from: data
        ) else { return }
        watchDirectRideReleaseTombstones = decoded
        pruneWatchDirectRideReleaseTombstones()
    }

    private func pruneWatchDirectRideReleaseTombstones() {
        let previousCount = watchDirectRideReleaseTombstones.count
        watchDirectRideReleaseTombstones.removeAll { $0.expiresAt <= Date() }
        if watchDirectRideReleaseTombstones.count != previousCount {
            persistWatchDirectRideReleaseTombstones()
        }
    }

    private func persistWatchDirectRideReleaseTombstones() {
        let defaults = UserDefaults.standard
        if watchDirectRideReleaseTombstones.isEmpty {
            defaults.removeObject(
                forKey: SettingsKeys.watchDirectRideReleaseTombstones
            )
            return
        }
        guard let data = try? PropertyListEncoder().encode(
            watchDirectRideReleaseTombstones
        ) else { return }
        defaults.set(
            data,
            forKey: SettingsKeys.watchDirectRideReleaseTombstones
        )
    }

    func reconnect() {
        clearDebugEvents()
        log("Debug log cleared for reconnect")
        autoReconnect = true
        resetReconnectionState()

        _ = reconcileCancelledPendingConnectionIfDisconnected(
            reason: "manual reconnect",
            resumeAutomaticPolicy: false
        )

        if let peripheral = connectedPeripheral {
            log("Restarting connection to the active Bike Computer")
            if pendingConnectionAfterDisconnect == nil {
                pendingConnectionAfterDisconnect =
                    lastConnectedPeripheralIdentifier ?? peripheral.identifier
            }
            stopMonitoringRSSI()
            beginPendingConnectionCancellationRecovery()
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }

        if lastConnectedPeripheralIdentifier == nil {
            // There is no trusted device to reconnect and no Settings screen
            // to own an explicit Nearby list. Re-enable the app-owned first-
            // device flow so the result is surfaced through the Nearby sheet.
            autoReconnect = false
            explicitDiscoveryRequested = false
            isExplicitDiscoveryPausedForCandidate = false
            ownershipLifecycle.interrupt()
            isPairingMode = false
            isOpportunisticDiscoverySuppressed = false
            pairingStatusMessage = nil
            pairingError = nil
            clearUnknownDiscoveryState()
            reconcileScanning(reason: "manual first-device rediscovery")
        } else {
            reconnectToLastDevice()
        }
    }

    func resumeAutoReconnectIfNeeded() {
        guard autoReconnect, !isConnected, !isConnecting,
              pendingPairingSession == nil else { return }
        reconnectTimer?.invalidate()
        reconnectToLastDevice()
    }

    func startDeviceDiscovery() {
        guard BLEDeviceOperationPolicy.canStartPairing(
            operationDeviceID: deviceOperationDeviceID
        ) else {
            pairingError = String(localized: "Wait for the current change to your Bicino to finish.")
            return
        }
        guard isApplicationActive else {
            pairingError = String(localized: "Keep the app open to search for a Bicino.")
            return
        }
        if isConnecting {
            cancelConnectionAttemptForDiscovery()
            return
        }
        guard !hasActiveBLESession else {
            pairingError = String(localized: "Disconnect the current Bicino before searching for another.")
            return
        }
        pairingError = nil
        pairingDiscoveryOrigin = nil
        explicitDiscoveryRequested = true
        isExplicitDiscoveryPausedForCandidate = false
        autoReconnect = false
        isOpportunisticDiscoverySuppressed = true
        nearbyBicinoCandidate = nil
        ownershipLifecycle.beginDiscovery()
        clearUnknownDiscoveryState()
        isPairingMode = true
        refreshPureExplicitDiscoveryPresentation()
        if requestWatchDirectRideReconciliation(
            forExplicitDiscovery: true
        ) {
            reconcileScanning(
                reason: "explicit discovery waiting for Apple Watch release"
            )
            return
        }
        guard !isUnknownDeviceDiscoverySuspended else {
            reconcileScanning(
                reason: "explicit discovery remains yielded to another enrollment"
            )
            return
        }
        guard isScanDriverPoweredOn else {
            // Retain explicit intent so Bluetooth-on resumes this user request
            // before any trusted reconnect can claim the radio.
            reconcileScanning(reason: "explicit discovery waiting for Bluetooth")
            return
        }
        reconcileScanning(reason: "explicit discovery requested")
    }

    func selectDiscoveredDeviceForPairing(
        _ row: DiscoveredBikeComputerDevice
    ) -> DiscoveredBikeComputerDevice? {
        guard explicitDiscoveryRequested,
              currentScanPurpose == .explicitDiscovery,
              let candidate = BLEExplicitDiscoveryPolicy.selection(
                  for: row, in: discoveredDevices
              ),
              discoveredPeripherals[candidate.peripheralIdentifier] != nil else {
            return nil
        }
        isExplicitDiscoveryPausedForCandidate = true
        stopPhysicalScan(reason: "explicit discovery candidate selected")
        discoveredPeripherals = discoveredPeripherals.filter {
            $0.key == candidate.peripheralIdentifier
        }
        discoveredDevices = [candidate]
        pairingStatusMessage = nil
        return candidate
    }

    func disconnectCurrentDeviceAndStartDiscovery() {
        guard isApplicationActive else {
            pairingError = String(localized: "Keep the app open to search for a Bicino.")
            return
        }
        guard !isConnecting else {
            pairingError = String(localized: "Wait for the current connection attempt to finish.")
            return
        }
        guard let peripheral = connectedPeripheral else {
            startDeviceDiscovery()
            return
        }
        guard BLEDeviceOperationPolicy.canStartPairing(
            operationDeviceID: deviceOperationDeviceID
        ) else {
            pairingError = String(localized: "Wait for the current change to your Bicino to finish.")
            return
        }
        pairingError = nil
        pairingDiscoveryOrigin = nil
        explicitDiscoveryRequested = true
        isExplicitDiscoveryPausedForCandidate = false
        isOpportunisticDiscoverySuppressed = true
        ownershipLifecycle.beginDiscovery()
        pairingStatusMessage = String(localized: "Disconnecting before searching nearby…")
        autoReconnect = false
        stopPhysicalScan(reason: "disconnect before explicit discovery")
        stopMonitoringRSSI()
        endLinkThenCancel(peripheral)
        log("Disconnecting current Bike Computer before explicit discovery")
    }

    func cancelDeviceDiscovery(resumeAutoReconnect: Bool = false) {
        let shouldResumeAutoReconnect = ownershipLifecycle.endDiscovery(
            resumeAutoReconnect: resumeAutoReconnect
        )
        explicitDiscoveryRequested = false
        isExplicitDiscoveryPausedForCandidate = false
        isPairingMode = false
        clearUnknownDiscoveryState()
        pairingStatusMessage = nil
        pairingError = nil
        watchDirectRideReconciliationTimeoutTimer?.invalidate()
        watchDirectRideReconciliationTimeoutTimer = nil
        if shouldResumeAutoReconnect {
            autoReconnect = true
            resumeAutoReconnectIfNeeded()
        } else {
            reconcileScanning(reason: "explicit discovery cancelled")
        }
    }

    /// Replace a stale or failed transport attempt with explicit nearby
    /// discovery. A board reset can change Core Bluetooth's peripheral
    /// identity while an unbounded trusted reconnect remains pending for the
    /// old identifier. Cancelling that attempt without retaining explicit
    /// intent leaves Settings idle and requires a second user action.
    func cancelConnectionAttemptForDiscovery() {
        guard isConnecting else {
            startDeviceDiscovery()
            return
        }

        if pendingPairingSession != nil || pendingPairingMaterial != nil ||
            pairingPrompt != nil || isPairingMode {
            cancelPairing()
        }

        let peripheral = connectedPeripheral
        autoReconnect = false
        suppressNextReconnect = false
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        pendingConnectionAfterDisconnect = nil
        pendingScannedConnectionIdentifier = nil
        pendingScannedConnectionTimeoutTimer?.invalidate()
        pendingScannedConnectionTimeoutTimer = nil
        explicitDiscoveryRequested = false
        isExplicitDiscoveryPausedForCandidate = false
        isPairingMode = false
        pairingDiscoveryOrigin = nil
        ownershipLifecycle.interrupt()
        clearUnknownDiscoveryState()
        if let peripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        clearConnectionState()
        pairingStatusMessage = nil
        pairingError = nil
        log("Connection attempt cancelled for explicit discovery")
        startDeviceDiscovery()
    }

    func pair(with candidate: DiscoveredBikeComputerDevice, name: String) {
        guard BLEDeviceOperationPolicy.canStartPairing(
            operationDeviceID: deviceOperationDeviceID
        ) else {
            pairingError = String(localized: "Wait for the current change to your Bicino to finish.")
            return
        }
        guard centralManager.state == .poweredOn else {
            pairingError = String(localized: "Turn on Bluetooth to add a Bicino.")
            return
        }
        guard let ownerID = deviceRegistry.installationOwnerID() else {
            pairingError = String(localized: "Could not create a secure owner identity on this iPhone.")
            return
        }
        locallyForgottenPeripheralIdentifiers.remove(candidate.peripheralIdentifier)
        do {
            pendingPairingSession = try DevicePairingSession(
                peripheralIdentifier: candidate.peripheralIdentifier,
                ownerID: ownerID,
                deviceName: name
            )
        } catch {
            pairingError = String(localized: "Could not begin secure pairing.")
            return
        }
        let discoveryOrigin: BLEDiscoveryOrigin =
            nearbyBicinoCandidate?.peripheralIdentifier ==
                candidate.peripheralIdentifier
                ? .opportunistic
                : .explicit
        pairingDiscoveryOrigin = discoveryOrigin
        if discoveryOrigin == .opportunistic {
            explicitDiscoveryRequested = false
            isExplicitDiscoveryPausedForCandidate = false
            isOpportunisticDiscoverySuppressed = true
            opportunisticCandidateExpiryTimer?.invalidate()
            opportunisticCandidateExpiryTimer = nil
        }
        pendingPairingCandidate = candidate
        _ = reconcileCancelledPendingConnectionIfDisconnected(
            reason: "pairing started",
            resumeAutomaticPolicy: false
        )
        let requiresConnectedDeviceHandoff = ownershipLifecycle.beginPairing(
            candidateIdentifier: candidate.peripheralIdentifier,
            connectedIdentifier: connectedPeripheral?.identifier
        )
        pendingPairingMaterial = nil
        pairingPrompt = nil
        isPairingConfirmationSubmitting = false
        pairingError = nil
        pairingStatusMessage = String(localized: "Connecting to \(candidate.advertisedName)…")
        isPairingMode = true
        autoReconnect = false
        stopPhysicalScan(reason: "selected Bike Computer is connecting")

        if requiresConnectedDeviceHandoff, let connectedPeripheral {
            pendingConnectionAfterDisconnect = candidate.peripheralIdentifier
            autoReconnect = false
            beginPendingConnectionCancellationRecovery()
            centralManager.cancelPeripheralConnection(connectedPeripheral)
            return
        }
        connectDiscoveredPeripheral(identifier: candidate.peripheralIdentifier)
    }

    private func submitPairingConfirmationAfterDevicePress(
        from peripheral: CBPeripheral
    ) -> Bool {
        guard let material = pendingPairingMaterial,
              connectedPeripheral?.identifier == peripheral.identifier,
              !isPairingConfirmationSubmitting,
              ownershipLifecycle.beginConfirmation(
                for: peripheral.identifier
              ) else { return false }
        isPairingConfirmationSubmitting = true
        // The fresh hardware button press is the user's matching-code
        // confirmation and proves physical access to this Bike Computer.
        deviceRegistry.markProvisionalOwnerKeyConfirmed(
            deviceID: material.deviceID
        )
        if pairingPrompt?.isReplacingExistingRegistration == true {
            deviceRegistry.authorizeProvisionalCredentialReplacement(
                deviceID: material.deviceID
            )
        }
        pairingStatusMessage = String(localized: "Registering this iPhone…")
        startAuthenticationTimeout(for: peripheral)
        enqueueAuthMessage(material.confirmationCommand)
        return true
    }

    func cancelPairing() {
        guard pendingPairingSession != nil || pendingPairingMaterial != nil ||
                pairingPrompt != nil || isPairingMode else { return }
        let hasActivePairing = pendingPairingSession != nil ||
            pendingPairingMaterial != nil || pairingPrompt != nil

        // Closing the naming sheet is not a transport cancellation. Keep the
        // automatic Nearby scan alive and, especially, do not disconnect a
        // currently selected Bike Computer before Continue has been tapped.
        guard hasActivePairing else {
            pairingError = nil
            return
        }
        let cancellation = ownershipLifecycle.cancel(
            connectedIdentifier: connectedPeripheral?.identifier
        )
        let shouldResumeExplicitDiscovery =
            pairingDiscoveryOrigin == .explicit &&
            explicitDiscoveryRequested &&
            isApplicationActive
        if let deviceID = pendingPairingMaterial?.deviceID,
           !deviceRegistry.isProvisionalOwnerKeyConfirmed(deviceID: deviceID) {
            deviceRegistry.removeProvisionalOwnerKey(deviceID: deviceID)
        }
        pendingPairingSession = nil
        pendingPairingMaterial = nil
        pendingPairingCandidate = nil
        pairingPrompt = nil
        isPairingConfirmationSubmitting = false
        pairingStatusMessage = nil
        pairingError = nil
        authFlowState = .idle
        pendingConnectionAfterDisconnect = nil
        pendingScannedConnectionIdentifier = nil
        pendingScannedConnectionTimeoutTimer?.invalidate()
        pendingScannedConnectionTimeoutTimer = nil
        pairingDiscoveryOrigin = nil
        isExplicitDiscoveryPausedForCandidate = false
        isPairingMode = shouldResumeExplicitDiscovery
        autoReconnect = !knownDevices.isEmpty &&
            !shouldResumeExplicitDiscovery
        if shouldResumeExplicitDiscovery {
            ownershipLifecycle.beginDiscovery()
            refreshPureExplicitDiscoveryPresentation()
        } else {
            explicitDiscoveryRequested = false
            isExplicitDiscoveryPausedForCandidate = false
            clearUnknownDiscoveryState()
        }
        if let peripheral = connectedPeripheral,
           cancellation.shouldDisconnectPairingPeripheral {
            if reconcileCancelledPendingConnectionIfDisconnected(
                reason: "pairing cancelled",
                resumeAutomaticPolicy: false
            ) {
                reconcileScanning(reason: "pairing cancelled")
                return
            }
            beginPendingConnectionCancellationRecovery()
            centralManager.cancelPeripheralConnection(peripheral)
        }
        reconcileScanning(reason: "pairing cancelled")
    }

    private func interruptPendingPairing(_ message: String) {
        guard pendingPairingSession != nil || pendingPairingMaterial != nil ||
                isPairingMode else { return }
        pendingPairingSession = nil
        ownershipLifecycle.interrupt()
        pendingPairingMaterial = nil
        pendingPairingCandidate = nil
        pairingPrompt = nil
        isPairingConfirmationSubmitting = false
        pendingConnectionAfterDisconnect = nil
        pendingScannedConnectionIdentifier = nil
        pendingScannedConnectionTimeoutTimer?.invalidate()
        pendingScannedConnectionTimeoutTimer = nil
        pairingDiscoveryOrigin = nil
        explicitDiscoveryRequested = false
        isExplicitDiscoveryPausedForCandidate = false
        isPairingMode = false
        clearUnknownDiscoveryState()
        pairingStatusMessage = nil
        pairingError = message
        authFlowState = .idle
        autoReconnect = !knownDevices.isEmpty
        reconcileScanning(reason: "pairing interrupted")
    }

    private func startDiscoveryFreshnessTimer() {
        discoveryFreshnessTimer?.invalidate()
        discoveryFreshnessTimer = Timer.scheduledOnMainActor(
            withTimeInterval: 2,
            repeats: true
        ) { [weak self] _ in
            guard let self, self.isDiscoveringDevices else { return }
            let retained = BLEDiscoveryFreshnessPolicy.retained(
                self.discoveredDevices
            )
            let retainedIdentifiers = Set(retained.map(\.peripheralIdentifier))
            self.discoveredDevices = retained
            self.discoveredPeripherals = self.discoveredPeripherals.filter {
                retainedIdentifiers.contains($0.key)
            }
            self.opportunisticObservations =
                self.opportunisticObservations.filter {
                    Date().timeIntervalSince($0.value.device.lastSeenAt) <=
                        BLEDiscoveryFreshnessPolicy.maximumAge
                }
            self.pairingStatusMessage = retained.isEmpty
                ? String(localized: "Looking for a Bicino nearby…")
                : nil
        }
    }

    private func scheduleOpportunisticCandidateSelection(
        generation: UInt64
    ) {
        guard opportunisticSelectionTimer == nil else { return }
        opportunisticSelectionTimer = Timer.scheduledOnMainActor(
            withTimeInterval: 1.0,
            repeats: false
        ) { [weak self] _ in
            self?.sealOpportunisticCandidate(generation: generation)
        }
    }

    private func sealOpportunisticCandidate(generation: UInt64) {
        opportunisticSelectionTimer = nil
        guard currentScanPurpose == .opportunisticDiscovery,
              isScanning,
              activeDiscoveryGeneration == generation,
              let selected = BLEOpportunisticCandidatePolicy.strongest(
                from: Array(opportunisticObservations.values),
                activeGeneration: generation,
                knownDevices: knownDevices
              ),
              discoveredPeripherals[
                selected.device.peripheralIdentifier
              ] != nil else {
            return
        }

        isOpportunisticDiscoverySuppressed = true
        stopPhysicalScan(
            reason: "automatic setup candidate \(selected.device.shortIdentifier) sealed"
        )
        discoveredPeripherals = discoveredPeripherals.filter {
            $0.key == selected.device.peripheralIdentifier
        }
        opportunisticObservations = [
            selected.device.peripheralIdentifier: selected
        ]
        isNearbyBicinoCandidatePresented = false
        // Publication deliberately follows the scan stop so SwiftUI cannot
        // display a candidate while Core Bluetooth is still scanning.
        nearbyBicinoCandidate = selected.device
        opportunisticCandidateExpiryTimer?.invalidate()
        let remainingFreshness = max(
            0.1,
            BLEDiscoveryFreshnessPolicy.maximumAge -
                Date().timeIntervalSince(selected.device.lastSeenAt)
        )
        opportunisticCandidateExpiryTimer = Timer.scheduledOnMainActor(
            withTimeInterval: remainingFreshness,
            repeats: false
        ) { [weak self] _ in
            guard let self,
                  !self.isNearbyBicinoCandidatePresented,
                  self.nearbyBicinoCandidate?.peripheralIdentifier ==
                    selected.device.peripheralIdentifier else { return }
            self.expireNearbyBicinoCandidate(
                peripheralIdentifier: selected.device.peripheralIdentifier
            )
        }
        log("Automatic setup candidate \(selected.device.shortIdentifier) is ready")
    }

    func connect(to device: KnownBikeComputerDevice) {
        guard watchDirectRidePreparedDeviceID == nil else {
            pairingError =
                String(localized: "End the Apple Watch direct ride before connecting from iPhone.")
            return
        }
        guard deviceOperationDeviceID == nil else {
            pairingError = String(localized: "Wait for the current change to your Bicino to finish.")
            return
        }
        deviceRegistry.activeDeviceID = device.deviceID
        refreshKnownDevices()
        autoReconnect = true
        _ = reconcileCancelledPendingConnectionIfDisconnected(
            reason: "device switch",
            resumeAutomaticPolicy: false
        )
        if let peripheral = connectedPeripheral {
            if peripheral.identifier == device.peripheralIdentifier, isConnected { return }
            pendingConnectionAfterDisconnect = device.peripheralIdentifier
            stopMonitoringRSSI()
            beginPendingConnectionCancellationRecovery()
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }
        reconnectToLastDevice()
    }

    func bindWatchConnectivityCoordinator(
        _ coordinator: any PhoneWatchControllerTransporting
    ) {
        watchConnectivityCoordinator = coordinator
    }

    func updateWatchConnectivityState(
        _ state: PhoneWatchConnectivityStateV1
    ) {
        let wasReady = watchConnectivityState.controllerAvailability
            .canPerformLiveEnrollment
        watchConnectivityState = state
        if !wasReady && state.controllerAvailability.canPerformLiveEnrollment {
            enrollmentTimeouts.removeAll()
            if watchControllerIDHex == nil {
                attemptAutomaticWatchControllerEnrollment()
            } else {
                attemptWatchControllerPromotion()
            }
        }
    }

    func isWatchControllerConfigured(
        for device: KnownBikeComputerDevice
    ) -> Bool {
        if connectedDeviceID == device.deviceID,
           hasReceivedWatchControllerStatus {
            return watchControllerIDHex != nil
        }
        return rememberedWatchControllerID(deviceID: device.deviceID) != nil
    }

    private func updateWatchControllerDeadline() {
        watchControllerDeadline?.invalidate()
        watchControllerDeadline = nil
        guard pendingWatchControllerOperation != nil,
              let deviceID = connectedDeviceID else { return }
        let generation = rideDeliveryConnectionGeneration
        watchControllerDeadline = Timer.scheduledOnMainActor(
            withTimeInterval: 15, repeats: false
        ) { [weak self] timer in
            guard let self, self.watchControllerDeadline === timer,
                  self.rideDeliveryConnectionGeneration == generation,
                  self.connectedDeviceID == deviceID,
                  let phase = self.pendingWatchControllerOperation else { return }
            let message = String(localized: "Keep the unlocked Apple Watch nearby, open its Bicino app, and try again.")
            self.failWatchControllerOperation(message)
            guard phase.awaitsFirmwareResponse else {
                // Only a WatchConnectivity callback is missing. No uncertain
                // firmware mutation or BLE write needs to be retried.
                return
            }
            self.enrollmentTimeouts[deviceID, default: 0] += 1
            self.hasReceivedWatchControllerStatus = false
            // A successful ATT callback cannot tell us whether a commit
            // persisted. The next authenticated CAP2 requests WCTRL_STATUS.
            if let peripheral = self.connectedPeripheral {
                self.retireLinkForRecovery(
                    peripheral: peripheral,
                    failureReason: .applicationTimeout,
                    diagnosticEvent: "watch_enrollment_timeout",
                    diagnosticFields: [
                        "reason": "watch_enrollment_timeout",
                        "phase": phase.diagnosticPhase,
                    ],
                    logMessage: "BLE Watch enrollment \(phase.diagnosticPhase) timed out; reconnecting"
                )
            }
        }
    }

    private func attemptAutomaticWatchControllerEnrollment() {
        guard let deviceID = connectedDeviceID,
              enrollmentTimeouts[deviceID, default: 0] < 2,
              let device = knownDevices.first(where: {
                  $0.deviceID == deviceID
              }) else { return }
        let shouldStart = WatchControllerAutomaticEnrollmentPolicyV1
            .shouldStart(
                firmwareSupportsScopedController:
                    supportsScopedWatchController,
                deviceConnectedAndAuthenticated:
                    isConnected(to: device) &&
                    authenticatedWriteSession != nil,
                controllerStatusKnown: hasReceivedWatchControllerStatus,
                hasController: watchControllerIDHex != nil,
                operationInFlight: pendingWatchControllerOperation != nil,
                availability:
                    watchConnectivityState.controllerAvailability
            )
        guard shouldStart else { return }
        enableWatchController(for: device)
    }

    private func attemptWatchControllerPromotion() {
        guard hasReceivedWatchControllerStatus, isNavigationReady,
              pendingWatchControllerOperation == nil,
              watchConnectivityState.controllerAvailability
                .canPerformLiveEnrollment,
              let deviceID = connectedDeviceID,
              let controllerIDHex = watchControllerIDHex,
              let controllerID = Data(ownershipHex: controllerIDHex),
              controllerID.count == 16,
              let watchConnectivityCoordinator else { return }
        let request = WatchControllerRequestV1(
            operation: .promote,
            deviceID: deviceID,
            controllerID: controllerID
        )
        pendingWatchControllerOperation = .promoting(request.requestID)
        let callbackBox = WeakBLEManagerSendableBox(self)
        watchConnectivityCoordinator.sendWatchControllerRequest(request) {
            result in
            DispatchQueue.main.async {
                guard let manager = callbackBox.value,
                      case .promoting(let requestID) = manager.pendingWatchControllerOperation,
                      requestID == request.requestID,
                      manager.connectedDeviceID == deviceID,
                      manager.watchControllerIDHex == controllerIDHex else {
                    return
                }
                manager.pendingWatchControllerOperation = nil
                switch result {
                case .success:
                    manager.watchControllerOperationError = nil
                case .failure(.rejected("credential_store")):
                    manager.watchControllerOperationError =
                        String(localized: "This Bicino is linked to a different or reset Apple Watch. Replacing a Watch requires resetting or deregistering this Bicino for now.")
                case .failure:
                    break
                }
            }
        }
    }

    func enableWatchController(for device: KnownBikeComputerDevice) {
        guard pendingWatchControllerOperation == nil else {
            watchControllerOperationError =
                String(localized: "Wait for the current Apple Watch change to finish.")
            return
        }
        guard isConnected(to: device), isNavigationReady,
              connectedDeviceID == device.deviceID,
              hasReceivedWatchControllerStatus, watchControllerIDHex == nil,
              authenticatedWriteSession != nil else {
            watchControllerOperationError =
                String(localized: "Connect securely to this Bicino first.")
            return
        }
        guard supportsScopedWatchController else {
            watchControllerOperationError =
                String(localized: "This Bicino's firmware does not support Apple Watch control.")
            return
        }
        guard let controllerID = Self.randomData(count: 16),
              let key = Self.randomData(count: 32),
              let credential = try? WatchControllerCredentialV1(
                deviceID: device.deviceID,
                controllerID: controllerID,
                key: key
              ) else {
            watchControllerOperationError =
                String(localized: "Could not create a secure Apple Watch credential.")
            return
        }
        watchControllerOperationError = nil
        watchControllerOperationStatus =
            String(localized: "Preparing Apple Watch navigation…")
        pendingWatchControllerOperation = .staging(credential)
        enqueueAuthMessage(
            "WCTRL_STAGE|\(credential.controllerIDHex)|\(credential.key.ownershipHex)"
        )
    }

    func revokeWatchController(for device: KnownBikeComputerDevice) {
        guard pendingWatchControllerOperation == nil else {
            watchControllerOperationError =
                String(localized: "Wait for the current Apple Watch change to finish.")
            return
        }
        guard isConnected(to: device),
              connectedDeviceID == device.deviceID,
              let controllerIDHex = watchControllerIDHex,
              let controllerID = Data(ownershipHex: controllerIDHex),
              controllerID.count == 16 else {
            watchControllerOperationError =
                String(localized: "Connect your Bicino and refresh its Apple Watch status first.")
            return
        }
        watchControllerOperationError = nil
        watchControllerOperationStatus =
            String(localized: "Revoking Apple Watch navigation…")
        pendingWatchControllerOperation = .revoking(
            deviceID: device.deviceID,
            controllerID: controllerID
        )
        enqueueAuthMessage("WCTRL_REVOKE|\(controllerIDHex)")
    }

    private static func randomData(count: Int) -> Data? {
        guard count > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) ==
                errSecSuccess,
              bytes.contains(where: { $0 != 0 }) else {
            return nil
        }
        return Data(bytes)
    }

    private func rememberedWatchControllerID(
        deviceID: String
    ) -> Data? {
        guard let records = UserDefaults.standard.dictionary(
            forKey: SettingsKeys.watchControllerIDsByDevice
        ) as? [String: String],
              let value = records[deviceID.lowercased()],
              let controllerID = Data(ownershipHex: value),
              controllerID.count == 16 else {
            return nil
        }
        return controllerID
    }

    private func rememberWatchControllerID(
        _ controllerID: Data?,
        deviceID: String
    ) {
        var records = UserDefaults.standard.dictionary(
            forKey: SettingsKeys.watchControllerIDsByDevice
        ) as? [String: String] ?? [:]
        let key = deviceID.lowercased()
        if let controllerID, controllerID.count == 16 {
            records[key] = controllerID.ownershipHex
        } else {
            records.removeValue(forKey: key)
        }
        if records.isEmpty {
            UserDefaults.standard.removeObject(
                forKey: SettingsKeys.watchControllerIDsByDevice
            )
        } else {
            UserDefaults.standard.set(
                records,
                forKey: SettingsKeys.watchControllerIDsByDevice
            )
        }
    }

    private func queueRememberedWatchControllerDeletion(
        deviceID: String
    ) {
        guard let controllerID = rememberedWatchControllerID(
            deviceID: deviceID
        ) else { return }
        watchConnectivityCoordinator?.queueWatchControllerRevocation(
            WatchControllerRequestV1(
                operation: .revoke,
                deviceID: deviceID,
                controllerID: controllerID
            )
        )
        rememberWatchControllerID(nil, deviceID: deviceID)
    }

    func rename(device: KnownBikeComputerDevice, to proposedName: String) {
        guard deviceOperationDeviceID == nil else {
            pairingError = String(localized: "Another change to your Bicino is still in progress.")
            return
        }
        guard connectedDeviceID == device.deviceID, isConnected else {
            pairingError = String(localized: "Connect to this Bicino before renaming it.")
            return
        }
        let name = DeviceOwnershipProtocol.normalizedName(proposedName)
        pairingError = nil
        pairingStatusMessage = String(localized: "Saving your Bicino's name…")
        pendingRenameDeviceID = device.deviceID
        deviceOperationDeviceID = device.deviceID
        deviceFeedbackDeviceID = device.deviceID
        startDeviceOperationTimeout(
            timeoutMessage: String(localized: "Your Bicino did not confirm the rename. Reconnect and try again.")
        )
        enqueueAuthMessage("NAME|\(Data(name.utf8).ownershipHex)")
    }

    func deregister(device: KnownBikeComputerDevice) {
        guard deviceOperationDeviceID == nil else {
            pairingError = String(localized: "Another change to your Bicino is still in progress.")
            return
        }
        guard connectedDeviceID == device.deviceID, isConnected, !device.isLegacy else {
            pairingError = String(localized: "Connect to this Bicino before deregistering it.")
            return
        }
        cancelDeregistrationConfirmation()
        pendingDeregistrationDeviceID = device.deviceID
        deviceOperationDeviceID = device.deviceID
        deviceFeedbackDeviceID = device.deviceID
        pairingError = nil
        pairingStatusMessage = String(localized: "Deregistering \(device.name)…")
        autoReconnect = false
        startDeviceOperationTimeout(
            timeoutMessage: String(localized: "Your Bicino did not confirm the deregister. Reconnect and try again.")
        )
        enqueueAuthMessage("UNPAIR")
    }

    func forgetLocally(device: KnownBikeComputerDevice) {
        guard deviceOperationDeviceID == nil else {
            pairingError = String(localized: "Another change to your Bicino is still in progress.")
            return
        }
        guard !isConnected(to: device) || device.isLegacy else {
            pairingError = String(localized: "Deregister the connected Bicino to remove ownership from both devices.")
            return
        }
        let wasActive = deviceRegistry.activeDeviceID == device.deviceID
        let wasPendingPeripheral = connectedPeripheral?.identifier == device.peripheralIdentifier
        guard deviceRegistry.remove(deviceID: device.deviceID) else {
            pairingError = String(localized: "Could not remove this Bicino’s secure credential from the iPhone. Try again.")
            return
        }
        queueRememberedWatchControllerDeletion(deviceID: device.deviceID)
        deviceScreenConfigurationController.clearCache(deviceID: device.deviceID)
        languagePreferences[device.deviceID] = nil
        if deregistrationConfirmationDeviceID == device.deviceID {
            cancelDeregistrationConfirmation()
        }

        locallyForgottenPeripheralIdentifiers.insert(device.peripheralIdentifier)
        if pendingScannedConnectionIdentifier == device.peripheralIdentifier {
            pendingScannedConnectionIdentifier = nil
        }
        discoveredPeripherals.removeValue(forKey: device.peripheralIdentifier)
        discoveredDevices.removeAll {
            $0.peripheralIdentifier == device.peripheralIdentifier
        }
        refreshKnownDevices()
        pairingError = nil
        pairingStatusMessage = nil
        deviceFeedbackDeviceID = nil

        let successorIdentifier = deviceRegistry.devices.first(where: {
            $0.deviceID == deviceRegistry.activeDeviceID
        })?.peripheralIdentifier
        if wasActive || wasPendingPeripheral {
            resetReconnectionState()
        }
        if BLELocalForgetPolicy.shouldStopScanning(
            wasActive: wasActive,
            hadPendingTransport: wasPendingPeripheral,
            hasSuccessor: successorIdentifier != nil
        ) {
            autoReconnect = false
            pendingConnectionAfterDisconnect = nil
            pendingScannedConnectionIdentifier = nil
            explicitDiscoveryRequested = false
            isExplicitDiscoveryPausedForCandidate = false
            isOpportunisticDiscoverySuppressed = true
            clearUnknownDiscoveryState()
            stopPhysicalScan(reason: "active Bike Computer forgotten locally")
            isPairingMode = false
        }
        if wasPendingPeripheral, let peripheral = connectedPeripheral {
            autoReconnect = successorIdentifier != nil
            invalidateAuthenticationForLocalForget()
            pendingConnectionAfterDisconnect = successorIdentifier
            if reconcileCancelledPendingConnectionIfDisconnected(
                reason: "local forget",
                resumeAutomaticPolicy: false
            ) {
                if let successorIdentifier {
                    connectDiscoveredPeripheral(identifier: successorIdentifier)
                }
                return
            }
            beginPendingConnectionCancellationRecovery()
            centralManager.cancelPeripheralConnection(peripheral)
        } else if wasActive, successorIdentifier != nil {
            autoReconnect = true
            reconnectToLastDevice()
        } else if wasActive {
            autoReconnect = false
        }
    }

    private func invalidateAuthenticationForLocalForget() {
        disconnectScreenClients()
        invalidateLease()
        authInfoFallbackTimer?.invalidate()
        authInfoFallbackTimer = nil
        authRetryTimer?.invalidate()
        authRetryTimer = nil
        authTimeoutTimer?.invalidate()
        authTimeoutTimer = nil
        pendingAuthNonce = nil
        authFlowState = .idle
        authenticatedWriteSession = nil
        ownerAuthenticationUsesProvisionalKey = false
        resetNavigationWriteResponseWait()
        queuedAuthMessages.removeAll()
        pendingPairingSession = nil
        pendingPairingMaterial = nil
        pendingPairingCandidate = nil
        pairingPrompt = nil
        isPairingConfirmationSubmitting = false
        navigationWriteEndpoint = nil
        advanceRideDeliveryConnectionGeneration(notifyFailure: true)
        navigationWriteQueue.removeAll()
        isConnected = false
        isNavigationReady = false
        connectedDeviceID = nil
    }

    func isConnected(to device: KnownBikeComputerDevice) -> Bool {
        isConnected && connectedDeviceID == device.deviceID
    }

    private func connectDiscoveredPeripheral(identifier: UUID) {
        if isApplicationActive, autoReconnect, pendingPairingSession == nil,
           identifier == lastConnectedPeripheralIdentifier {
            reconnectToLastDevice()
            return
        }
        if let peripheral = discoveredPeripherals[identifier] ??
            centralManager.retrievePeripherals(withIdentifiers: [identifier]).first {
            connectToPeripheral(peripheral)
        } else {
            pendingScannedConnectionIdentifier = identifier
            pairingError = nil
            pairingStatusMessage = String(localized: "Looking for the selected Bicino…")
            startPendingScannedConnectionTimeout(for: identifier)
            reconcileScanning(reason: "selected Bike Computer not cached")
        }
    }

    private func startPendingScannedConnectionTimeout(for identifier: UUID) {
        pendingScannedConnectionTimeoutTimer?.invalidate()
        pendingScannedConnectionTimeoutTimer = Timer.scheduledOnMainActor(
            withTimeInterval: BLEPendingScanPolicy.timeout,
            repeats: false
        ) { [weak self] _ in
            guard let self,
                  self.pendingScannedConnectionIdentifier == identifier else {
                return
            }
            self.pendingScannedConnectionIdentifier = nil
            self.pendingScannedConnectionTimeoutTimer = nil
            if self.isScanning {
                self.stopPhysicalScan(
                    reason: "selected Bike Computer scan timed out"
                )
            }
            self.isPairingMode = false
            self.pairingStatusMessage = nil
            self.pairingError = String(localized: "Could not find that Bicino. Move closer and try again.")
        }
    }

    private func startDeviceOperationTimeout(timeoutMessage: String) {
        deviceOperationTimeoutTimer?.invalidate()
        deviceOperationTimeoutTimer = Timer.scheduledOnMainActor(withTimeInterval: 12, repeats: false) { [weak self] _ in
            guard let self,
                  self.pendingRenameDeviceID != nil || self.pendingDeregistrationDeviceID != nil else { return }
            self.pendingRenameDeviceID = nil
            self.pendingDeregistrationDeviceID = nil
            self.deviceOperationDeviceID = nil
            self.deviceOperationTimeoutTimer = nil
            self.pairingStatusMessage = nil
            self.pairingError = timeoutMessage
            self.autoReconnect = true
            self.scheduleReconnectWithBackoff()
        }
    }
    
    /// Send navigation data to ESP32: "IconID|Distance|Instruction", the
    /// instruction as action and street (`DeviceInstructionPacketV1`).
    @discardableResult
    func sendNavigationData(_ data: String, turn: NavigationTurnV1? = nil) -> Bool {
        let isIdle = data == WatchRidePacketEncoderV1.navigationIdlePacket
        if !isIdle {
            supersedePendingNavigationClear()
        }
        guard let endpoint = navigationWriteEndpoint,
              isConnected,
              isNavigationReady else {
            log("Cannot send: not connected or navigation not ready")
            return false
        }
        // Firmware without the device language reads one-part English
        // sentences only. The clear still goes out.
        guard isIdle || navigationTurnsAllowed else {
            log(navigationRequiresFirmwareUpdate
                ? "Navigation not sent: the Bicino needs a firmware update"
                : "Navigation not sent: waiting for the Bicino's capabilities")
            return false
        }

        let maxLength = min(endpoint.maximumWriteLength, NavigationPacketBuilder.protocolMaxBytes)
        guard let dataToSend = NavigationPacketBuilder.data(
            from: data,
            maxLength: maxLength,
            turn: turn,
            letterSet: deviceLetterSet,
            language: deviceLanguageRecord?.activeLanguage ?? .en
        ) else {
            log("Failed to encode navigation data")
            return false
        }
        
        guard enqueueNavigationWrite(
            dataToSend,
            endpoint: endpoint,
            label: "navigation",
            writeClass: .navigationSnapshot,
            coalescingKey: DeviceBLEProtocol.navigationSnapshotCoalescingKey,
            prioritized: true
        ) else {
            log("Navigation snapshot not queued: priority lane unavailable")
            return false
        }
        log("Queued navigation packet: \(dataToSend.count) bytes")
        return true
    }
    
    /// Send route geometry data to ESP32.
    /// Format: [StartLat:4][StartLon:4][DeltaLat:2][DeltaLon:2]...
    @discardableResult
    func sendRouteGeometry(_ data: Data) -> Bool {
        if !data.isEmpty { supersedePendingNavigationClear() }
        guard let peripheral = connectedPeripheral,
              isConnected,
              isNavigationReady else {
            log("Cannot send geometry: BLE not ready")
            return false
        }

        let maxLength = navigationWriteEndpoint?.maximumWriteLength ?? 0
        // Silent legacy peers still get one best-effort empty route. If it
        // waits behind another write, a new route or real CAP must retire it.
        let provisionalID = data.isEmpty && capabilitiesAreProvisional ? pendingNavigationClear?.id : nil
        let stillCurrent: (() -> Bool)? = provisionalID.map { id in
            { [weak self] in self?.capabilitiesAreProvisional == true && self?.pendingNavigationClear?.id == id }
        }
        if let characteristic = routeGeometryCharacteristic,
           let endpoint = navigationWriteEndpoint,
           let writeType = preferredWriteType(for: characteristic) {
            let expectsWriteResponse = writeType == .withResponse
            guard data.count <= endpoint.maximumWriteLength,
                  data.count + (authenticatedWriteSession == nil
                    ? 0 : AuthenticatedBLEWriteSession.frameOverhead) <=
                    peripheral.maximumWriteValueLength(for: writeType) else {
                log("Cannot send geometry: \(data.count) bytes exceeds write limit \(maxLength)")
                return false
            }

            guard enqueueNavigationWrite(
                data,
                endpoint: endpoint,
                label: "native route geometry",
                isStillValid: stillCurrent,
                writeClass: .route,
                coalescingKey: data.isEmpty ? nil : "route-geometry-snapshot",
                atomically: true,
                transportWrite: { [weak self, weak peripheral, weak characteristic] payload in
                    guard let self, let peripheral, let characteristic else { return }
                    self.writeDeviceData(
                        payload,
                        to: characteristic,
                        on: peripheral,
                        type: writeType
                    )
                },
                transportCanSend: { [weak self, weak peripheral] in
                    guard let self, let peripheral else { return false }
                    return expectsWriteResponse
                        ? !self.writeWithResponseInFlight
                        : peripheral.canSendWriteWithoutResponse
                },
                transportExpectsWriteResponse: expectsWriteResponse,
                transportCharacteristicUUIDString:
                    characteristic.uuid.uuidString
            ) else {
                log("Route geometry not queued: write queue unavailable")
                return false
            }
            log("Queued native route geometry: \(data.count) bytes")
            return true
        }

        var fallback = Data(DeviceBLEProtocol.routeGeometryFallbackPrefix.utf8)
        fallback.append(data)
        guard fallback.count <= maxLength else {
            log("Cannot send geometry: \(data.count) bytes exceeds write limit \(maxLength)")
            return false
        }

        return sendFallbackMapPacket(
            fallback,
            label: "route geometry",
            writeClass: .route,
            isStillValid: stillCurrent,
            atomically: true
        )
    }

    /// Own the desired clear across connection attempts until application ACK.
    func clearRouteGeometry() {
        // A repeated clear, even after intervening queued guidance, can share
        // the existing receipt. Never remove a sibling of a started command.
        navigationWriteQueue.removePendingWrites(ofClass: .route, preservingCommands: true)
        navigationWriteQueue.removePendingWrites(ofClass: .navigationSnapshot, preservingCommands: true)
        pendingNavigationClear = NavigationClearIntent(
            id: UUID(), peripheralID: connectedPeripheral?.identifier
                ?? lastConnectedPeripheralIdentifier)
        retryPendingNavigationClear()
    }

    private func supersedePendingNavigationClear() {
        pendingNavigationClear = nil
        let obsolete = pendingRideApplicationDeliveries.values.filter {
            $0.commandType == .navigationClear && $0.retryCount == 0 &&
                $0.physicallyDispatchedMembers.isEmpty
        }.map(\.commandID)
        for id in obsolete { finishRideApplicationDelivery(commandID: id, outcome: .dropped) }
    }

    private func retryPendingNavigationClear() {
        guard let intent = pendingNavigationClear, isConnected, isNavigationReady,
              hasReceivedDeviceCapabilities, !watchLeadsRide,
              intent.peripheralID == nil || intent.peripheralID == connectedPeripheral?.identifier,
              !pendingRideApplicationDeliveries.values.contains(where: {
                  $0.commandType == .navigationClear
              }) else { return }
        if let acknowledged = sendAcknowledgedNavigationClear() {
            if !acknowledged {
                recoverFromRideApplicationFailure("critical navigation clear admission failed",
                                                  failureReason: .criticalAdmissionFailed)
            }
        } else if sendRouteGeometry(Data()), !capabilitiesAreProvisional {
            // Only a confirmed legacy response settles the logical intent.
            pendingNavigationClear = nil
        }
    }

    /// Returns nil only for peers that do not advertise application receipts.
    /// Missing required characteristics on an advertised contract fails closed.
    private func sendAcknowledgedNavigationClear() -> Bool? {
        guard supportsRideDeliveryAcknowledgement else { return nil }
#if HOST_TESTING
        if let endpoint = navigationClearEndpointForTesting {
            return enqueueNavigationClearGroup { index, payload, id, dispatched, dropped, failed in
                NavigationWrite(data: payload, label: "clear test member", transportWrite: endpoint.write,
                    onWrite: dispatched, onDrop: dropped, onWriteFailure: failed,
                    transportCanSend: endpoint.canSend,
                    transportExpectsWriteResponse: endpoint.expectsWriteResponse,
                    applicationCommandID: id, writeClass: index == 0 ? .route : .navigationSnapshot)
            }
        }
#endif
        guard isConnected,
              isNavigationReady,
              let peripheral = connectedPeripheral,
              let routeCharacteristic = routeGeometryCharacteristic,
              let navigationCharacteristic,
              let routeWriteType = preferredWriteType(
                for: routeCharacteristic
              ),
              let navigationWriteType = preferredWriteType(
                for: navigationCharacteristic
              ) else {
            log("Ride acknowledgement capability present without clear characteristics")
            return false
        }

        let characteristics = [routeCharacteristic, navigationCharacteristic]
        let writeTypes = [routeWriteType, navigationWriteType]
        return enqueueNavigationClearGroup { [weak self, weak peripheral]
            index, payload, commandID, onDispatch, onDropped, onFailure in
            guard let self, let peripheral,
                  characteristics.indices.contains(index),
                  let characteristic = characteristics[index] as CBCharacteristic?,
                  writeTypes.indices.contains(index) else { return nil }
            let writeType = writeTypes[index]
            let expectsWriteResponse = writeType == .withResponse
            guard payload.count + AuthenticatedBLEWriteSession.frameOverhead <=
                    peripheral.maximumWriteValueLength(for: writeType) else {
                return nil
            }
            return NavigationWrite(
                data: payload,
                label: "acknowledged navigation clear \(index + 1)/2",
                transportWrite: { [weak self, weak peripheral, weak characteristic] data in
                    guard let self, let peripheral, let characteristic else {
                        return
                    }
                    self.writeDeviceData(
                        data,
                        to: characteristic,
                        on: peripheral,
                        type: writeType
                    )
                },
                onWrite: onDispatch,
                onDrop: onDropped,
                onWriteFailure: onFailure,
                transportCanSend: { [weak self, weak peripheral] in
                    guard let self, let peripheral else { return false }
                    return expectsWriteResponse
                        ? !self.writeWithResponseInFlight
                        : peripheral.canSendWriteWithoutResponse
                },
                transportExpectsWriteResponse: expectsWriteResponse,
                transportCharacteristicUUIDString:
                    characteristic.uuid.uuidString,
                applicationCommandID: commandID,
                writeClass: index == 0 ? .route : .navigationSnapshot,
                // All members of one command share a command-specific key.
                // That permits an idempotent retry to replace only itself and
                // prevents an older retry from coalescing away newer state.
                coalescingKey:
                    "ride-clear-\(commandID.uuidString.lowercased())"
            )
        }
    }

    /// Temporarily gives one developer workflow ownership of device GPS
    /// writes. NavigationEngine keeps its latest physical fix while this lease
    /// is held, but does not enqueue physical fixes during the override.
    func beginDeviceGPSOverride() -> UUID? {
        guard deviceGPSOverrideToken == nil else {
            log("Cannot begin device GPS override: another owner is active")
            return nil
        }
        let token = UUID()
        deviceGPSOverrideToken = token
        // Physical fixes queued before the lease must not follow the first
        // fixture marker and make that marker describe the wrong position.
        navigationWriteQueue.removePendingWrites(ofClass: .gpsPosition)
        return token
    }

    func endDeviceGPSOverride(_ token: UUID) {
        guard deviceGPSOverrideToken == token else { return }
        navigationWriteQueue.removePendingWrites(
            withCoalescingKey: DeviceBLEProtocol.rendererBenchmarkSampleCoalescingKey
        )
        deviceGPSOverrideToken = nil
        onDeviceGPSOverrideEnded?()
    }

    var allowsAutomaticDeviceGPSWrites: Bool {
        deviceGPSOverrideToken == nil
    }

    private var gpsSampleClockCache = RideGPSSampleClockCache()

    /// Send GPS position and optional ride telemetry to ESP32.
    /// Format: 30-byte legacy payload plus the negotiated 6-byte GPS-quality tail.
    @discardableResult
    func sendGPSPosition(
        lat: Double,
        lon: Double,
        heading: Double? = nil,
        speedMetersPerSecond: Double? = nil,
        altitudeMeters: Double? = nil,
        distanceTraveledMeters: Double? = nil,
        elapsedSeconds: TimeInterval? = nil,
        routeRemainingMeters: Double? = nil,
        horizontalAccuracyMeters: Double? = nil,
        locationTimestamp: Date? = nil
    ) -> Bool {
        guard phoneLease.phase == .disconnected ||
                (phoneLease.negotiated && !watchLeadsRide &&
                    (!phoneLease.explicitLease || phoneLease.maySendPosition)) else { return false }
        let sampleClock = gpsSampleClockCache.sample(locationTimestamp)
        guard isConnected,
              let endpoint = navigationWriteEndpoint,
              isNavigationReady else {
            log("Cannot send GPS position: BLE not ready")
            return false
        }

        let wireHeading = DeviceGPSHeadingWirePolicy.heading(
            heading,
            supportsExplicitInvalidHeading: supportsExplicitInvalidGPSHeading
        )
        let includeRideDetectionQuality = supportsGPSPositionQualityV1
        var originalData = DeviceGPSPacketBuilder.data(
                lat: lat,
                lon: lon,
                heading: wireHeading,
                speedMetersPerSecond: speedMetersPerSecond,
                altitudeMeters: altitudeMeters,
                distanceTraveledMeters: distanceTraveledMeters,
                elapsedSeconds: elapsedSeconds,
                routeRemainingMeters: routeRemainingMeters,
                horizontalAccuracyMeters: horizontalAccuracyMeters,
                locationTimestamp: locationTimestamp,
                includeRideDetectionQuality: includeRideDetectionQuality
            )
        if phoneLease.explicitLease && !phoneLease.maySendRide && originalData.count >= 26 {
            // Keep position quality without supplying ride totals from an idle phone.
            let end = min(originalData.count, 30)
            originalData.replaceSubrange(18..<end, with: repeatElement(UInt8.max, count: end - 18))
        }
        let dispatch = RideGPSDispatch(frame: originalData, sampleClock: sampleClock)
        let buildData = { dispatch.payload() }
        let data = buildData()

        if let peripheral = connectedPeripheral,
           let characteristic = gpsPositionCharacteristic {
            let route = GPSPositionWriteRouting.route(
                hasNativeWriteWithResponse:
                    characteristic.properties.contains(.write),
                hasNativeWriteWithoutResponse:
                    characteristic.properties.contains(.writeWithoutResponse),
                payloadLength: data.count,
                protectionOverhead: authenticatedWriteSession == nil
                    ? 0
                    : AuthenticatedBLEWriteSession.frameOverhead,
                withResponseMaximum: peripheral.maximumWriteValueLength(
                    for: .withResponse
                ),
                withoutResponseMaximum: peripheral.maximumWriteValueLength(
                    for: .withoutResponse
                )
            )
            let writeType: CBCharacteristicWriteType?
            switch route {
            case .nativeWithoutResponse:
                writeType = CBCharacteristicWriteType.withoutResponse
            case .nativeWithResponse:
                writeType = CBCharacteristicWriteType.withResponse
            case .navigationFallback:
                writeType = nil
            }
            if let writeType {
                let expectsWriteResponse = writeType == .withResponse
                guard enqueueNavigationWrite(
                    data,
                    endpoint: endpoint,
                    label: "native GPS position",
                    writeClass: .gpsPosition,
                    coalescingKey: DeviceBLEProtocol.gpsPositionCoalescingKey,
                    transportWrite: { [weak self, weak peripheral, weak characteristic] _ in
                        guard let self, let peripheral, let characteristic else { return }
                        self.writeDeviceData(
                            buildData(),
                            to: characteristic,
                            on: peripheral,
                            type: writeType
                        )
                    },
                    transportCanSend: { [weak self, weak peripheral] in
                        if expectsWriteResponse {
                            return self?.writeWithResponseInFlight == false
                        }
                        return peripheral?.canSendWriteWithoutResponse ?? false
                    },
                    transportExpectsWriteResponse: expectsWriteResponse,
                    transportCharacteristicUUIDString:
                        characteristic.uuid.uuidString
                ) else {
                    log("GPS position not queued: write queue unavailable")
                    return false
                }
                if let heading {
                    log(String(format: "Queued native GPS position: heading=%.0f", heading))
                } else {
                    log("Queued native GPS position: heading=invalid")
                }
                return true
            }
        }

        let buildFallback = {
            var fallback = Data(
                DeviceBLEProtocol.gpsPositionFallbackPrefix.utf8
            )
            fallback.append(buildData())
            return fallback
        }
        let fallback = buildFallback()
        guard fallback.count <= endpoint.maximumWriteLength else {
            log("Cannot send GPS position fallback: write limit exceeded")
            return false
        }
        return sendFallbackMapPacket(
            fallback,
            label: "GPS position",
            writeClass: .gpsPosition,
            coalescingKey: DeviceBLEProtocol.gpsPositionCoalescingKey,
            payloadProvider: buildFallback
        )
    }

    /// Relays one fixed ride-automation frame only after authentication and
    /// explicit capability negotiation.
    @discardableResult
    func sendRideAutomationFrame(_ frame: RideAutomationFrame) -> Bool {
        guard !watchLeadsRide else { return false }
        // Routine resynchronization must never take the lease from an idle
        // bike. Configuration updates and acknowledgements to board-initiated
        // starts may acquire a transient lease when needed.
        if frame.kind == .resynchronize {
            guard mayWriteRide else { return false }
        }
        guard let data = frame.encoded(),
              isConnected,
              isNavigationReady,
              hasReceivedDeviceCapabilities,
              supportsRideAutomation,
              let endpoint = navigationWriteEndpoint else { return false }

        if let peripheral = connectedPeripheral,
           let characteristic = rideAutomationCharacteristic,
           let writeType = preferredWriteType(for: characteristic),
           data.count + AuthenticatedBLEWriteSession.frameOverhead <=
              peripheral.maximumWriteValueLength(for: writeType) {
            let expectsWriteResponse = writeType == .withResponse
            return enqueueNavigationWrite(
                data,
                endpoint: endpoint,
                label: "native ride automation",
                writeClass: .rideControl,
                prioritized: true,
                atomically: true,
                transportWrite: { [weak self, weak peripheral, weak characteristic] payload in
                    guard let self, let peripheral, let characteristic else {
                        return
                    }
                    self.writeDeviceData(
                        payload,
                        to: characteristic,
                        on: peripheral,
                        type: writeType
                    )
                },
                transportCanSend: { [weak self, weak peripheral] in
                    guard let self, let peripheral else { return false }
                    return expectsWriteResponse
                        ? !self.writeWithResponseInFlight
                        : peripheral.canSendWriteWithoutResponse
                },
                transportExpectsWriteResponse: expectsWriteResponse,
                transportCharacteristicUUIDString:
                    characteristic.uuid.uuidString
            )
        }

        var fallback = Data(DeviceBLEProtocol.rideAutomationFallbackPrefix.utf8)
        fallback.append(data)
        if let peripheral = connectedPeripheral,
           let characteristic = settingsCharacteristic,
           let writeType = preferredWriteType(for: characteristic),
           fallback.count + AuthenticatedBLEWriteSession.frameOverhead <=
                peripheral.maximumWriteValueLength(for: writeType) {
            let expectsWriteResponse = writeType == .withResponse
            return enqueueNavigationWrite(
                fallback,
                endpoint: endpoint,
                label: "fallback ride automation",
                writeClass: .rideControl,
                prioritized: true,
                atomically: true,
                transportWrite: { [weak self, weak peripheral, weak characteristic] payload in
                    guard let self, let peripheral, let characteristic else {
                        return
                    }
                    self.writeDeviceData(
                        payload,
                        to: characteristic,
                        on: peripheral,
                        type: writeType
                    )
                },
                transportCanSend: { [weak self, weak peripheral] in
                    guard let self, let peripheral else { return false }
                    return expectsWriteResponse
                        ? !self.writeWithResponseInFlight
                        : peripheral.canSendWriteWithoutResponse
                },
                transportExpectsWriteResponse: expectsWriteResponse,
                transportCharacteristicUUIDString:
                    characteristic.uuid.uuidString
            )
        }

        guard fallback.count <= endpoint.maximumWriteLength else {
            log("Ride automation fallback exceeds negotiated write length")
            return false
        }
        return sendFallbackMapPacket(
            fallback,
            label: "ride automation",
            writeClass: .rideControl,
            prioritized: true,
            atomically: true
        )
    }

    @discardableResult
    func sendWorkoutTelemetryFrame(
        _ frame: Data,
        prioritized: Bool = false,
        onWrite: (() -> Void)? = nil,
        onDrop: (() -> Void)? = nil,
        onWriteFailure: (() -> Void)? = nil
    ) -> Bool {
        let hasValidLength: Bool
        switch frame.first {
        case 1, 2, 4:
            hasValidLength = frame.count ==
                DeviceBLEProtocol.workoutTelemetryFrameLength
        case 3:
            hasValidLength = frame.count ==
                DeviceBLEProtocol.workoutTelemetryOriginFrameLength
        default:
            hasValidLength = false
        }
        guard hasValidLength else {
            log("Rejected malformed workout telemetry frame")
            return false
        }
        guard isConnected,
              isNavigationReady,
              hasReceivedDeviceCapabilities,
              supportsWorkoutTelemetry,
              let navigationEndpoint = navigationWriteEndpoint else {
            return false
        }
        if frame.first == 4, !supportsWatchGPSMotionEvidenceV1 {
            return false
        }

        let isCore = frame.first == 1
        if prioritized, isCore,
           supportsRideDeliveryAcknowledgement,
           workoutTelemetryCharacteristic != nil {
            return sendAcknowledgedWorkoutTelemetryGroup(
                frames: [frame],
                onWrite: { _ in onWrite?() },
                onDrop: { _ in onDrop?() },
                onWriteFailure: { _ in onWriteFailure?() }
            )
        }
        let coalescingKey: String
        switch frame.first {
        case 1:
            coalescingKey =
                DeviceBLEProtocol.workoutTelemetryCoreCoalescingKey
        case 2:
            coalescingKey =
                DeviceBLEProtocol.workoutTelemetryExtendedCoalescingKey
        case 4:
            coalescingKey =
                DeviceBLEProtocol.workoutTelemetryMotionCoalescingKey
        default:
            coalescingKey =
                DeviceBLEProtocol.workoutTelemetryOriginCoalescingKey
        }
        guard let write = workoutTelemetryWrite(
            frame,
            navigationEndpoint: navigationEndpoint,
            coalescingKey: coalescingKey,
            onWrite: onWrite,
            onDrop: onDrop,
            onWriteFailure: onWriteFailure
        ) else { return false }
        let didEnqueue = navigationWriteQueue.enqueueCoalescing(
            write,
            prioritized: prioritized && isCore
        )
        guard didEnqueue else {
            log("Workout telemetry frame not queued: write queue unavailable")
            return false
        }
        flushPendingNavigationWrites(endpoint: navigationEndpoint)
        scheduleNavigationFlushRetryIfNeeded()
        return true
    }

    /// Admits the correlated core and extended frames, plus optional transition
    /// provenance, as one queue transaction.
    /// Firmware publishes a generated update only after both halves arrive, so
    /// exposing the core to the transport before the extended frame is admitted
    /// can leave the device displaying no workout state under backpressure.
    @discardableResult
    func sendWorkoutTelemetryPair(
        core: Data,
        extended: Data,
        origin: Data? = nil,
        zoneContext: WorkoutZoneDeviceContextV1? = nil,
        prioritized: Bool,
        onWrite: @escaping (Data) -> Void,
        onDrop: @escaping (Data) -> Void,
        onWriteFailure: @escaping (Data) -> Void
    ) -> Bool {
        guard core.count == DeviceBLEProtocol.workoutTelemetryFrameLength,
              core.first == 1,
              extended.count == DeviceBLEProtocol.workoutTelemetryFrameLength,
              extended.first == 2,
              origin == nil || (
                  origin?.count ==
                    DeviceBLEProtocol.workoutTelemetryOriginFrameLength
                      && origin?.first == 3
              ) else {
            return false
        }

        var zones: [Data] = []
        if supportsWorkoutZonesV1, origin != nil, workoutZoneSequence < UInt32.max {
            workoutZoneSequence += 1
            zones = WorkoutZoneDeviceCodecV1.packets(for: zoneContext,
                sequence: workoutZoneSequence, pairGeneration: core[1] >> 6, at: Date())
        }
        if prioritized,
           supportsRideDeliveryAcknowledgement,
           workoutTelemetryCharacteristic != nil {
            return sendAcknowledgedWorkoutTelemetryGroup(
                frames: [core, extended] + (origin.map { [$0] } ?? []) + zones,
                onWrite: onWrite,
                onDrop: onDrop,
                onWriteFailure: onWriteFailure
            )
        }

        guard
              isConnected,
              isNavigationReady,
              hasReceivedDeviceCapabilities,
              supportsWorkoutTelemetry,
              let navigationEndpoint = navigationWriteEndpoint,
              let coreWrite = workoutTelemetryWrite(
                  core,
                  navigationEndpoint: navigationEndpoint,
                  coalescingKey:
                    DeviceBLEProtocol.workoutTelemetryCoreCoalescingKey,
                  onWrite: { onWrite(core) },
                  onDrop: { onDrop(core) },
                  onWriteFailure: { onWriteFailure(core) }
              ),
              let extendedWrite = workoutTelemetryWrite(
                  extended,
                  navigationEndpoint: navigationEndpoint,
                  coalescingKey:
                    DeviceBLEProtocol.workoutTelemetryExtendedCoalescingKey,
                  onWrite: { onWrite(extended) },
                  onDrop: { onDrop(extended) },
                  onWriteFailure: { onWriteFailure(extended) }
              ) else {
            return false
        }

        var writes = [coreWrite, extendedWrite]
        if let origin {
            guard let originWrite = workoutTelemetryWrite(
                origin,
                navigationEndpoint: navigationEndpoint,
                coalescingKey:
                    DeviceBLEProtocol.workoutTelemetryOriginCoalescingKey,
                onWrite: { onWrite(origin) },
                onDrop: { onDrop(origin) },
                onWriteFailure: { onWriteFailure(origin) }
            ) else {
                return false
            }
            writes.append(originWrite)
        }
        for zone in zones {
            guard let write = workoutTelemetryWrite(zone,
                navigationEndpoint: navigationEndpoint,
                coalescingKey: "workout-zone-\(zone[2])",
                onWrite: { onWrite(zone) }, onDrop: { onDrop(zone) },
                onWriteFailure: { onWriteFailure(zone) }) else { return false }
            writes.append(write)
        }
        let didEnqueue = prioritized
            ? navigationWriteQueue.enqueuePrioritizedAtomically(writes)
            : navigationWriteQueue.enqueueAtomically(writes)
        guard didEnqueue else {
            log("Workout telemetry pair not queued: insufficient write queue capacity")
            return false
        }
        flushPendingNavigationWrites(endpoint: navigationEndpoint)
        scheduleNavigationFlushRetryIfNeeded()
        return true
    }

    private func sendAcknowledgedWorkoutTelemetryGroup(
        frames: [Data],
        onWrite: @escaping (Data) -> Void,
        onDrop: @escaping (Data) -> Void,
        onWriteFailure: @escaping (Data) -> Void
    ) -> Bool {
        guard isConnected,
              isNavigationReady,
              hasReceivedDeviceCapabilities,
              supportsWorkoutTelemetry,
              navigationWriteEndpoint != nil,
              let peripheral = connectedPeripheral,
              let characteristic = workoutTelemetryCharacteristic,
              let writeType = preferredWriteType(for: characteristic) else {
            return false
        }
        let expectsWriteResponse = writeType == .withResponse
        return enqueueAcknowledgedRideApplicationGroup(
            commandType: .workoutState,
            payloads: frames,
            completionHandlers: frames.map { frame in { onWrite(frame) } },
            dropHandlers: frames.map { frame in { onDrop(frame) } },
            failureHandlers: frames.map { frame in
                { onWriteFailure(frame) }
            }
        ) { [weak self, weak peripheral, weak characteristic]
            index, payload, commandID, onDispatch, onDropped, onFailure in
            guard let self, let peripheral, let characteristic,
                  payload.count + AuthenticatedBLEWriteSession.frameOverhead <=
                    peripheral.maximumWriteValueLength(for: writeType) else {
                return nil
            }
            let zone = frames[index].first == WorkoutZoneDeviceCodecV1.frameKind
                ? RideBLEZoneDispatch(frame: frames[index]) : nil
            return NavigationWrite(
                data: payload,
                label: "acknowledged workout telemetry \(index + 1)/\(frames.count)",
                prepareData: zone.map { zone in {
                    Data(payload.prefix(RideBLEGeneratedProtocolV1.applicationCommandHeaderBytes)) + zone.payload()
                } },
                transportWrite: { [weak self, weak peripheral, weak characteristic] data in
                    guard let self, let peripheral, let characteristic else {
                        return
                    }
                    self.writeDeviceData(
                        data,
                        to: characteristic,
                        on: peripheral,
                        type: writeType
                    )
                },
                onWrite: onDispatch,
                onDrop: onDropped,
                onWriteFailure: onFailure,
                transportCanSend: { [weak self, weak peripheral] in
                    guard let self, let peripheral else { return false }
                    return expectsWriteResponse
                        ? !self.writeWithResponseInFlight
                        : peripheral.canSendWriteWithoutResponse
                },
                transportExpectsWriteResponse: expectsWriteResponse,
                transportCharacteristicUUIDString:
                    characteristic.uuid.uuidString,
                applicationCommandID: commandID,
                writeClass: .workoutTelemetry,
                coalescingKey:
                    "ride-workout-\(commandID.uuidString.lowercased())"
            )
        }
    }

    private typealias RideGroupWriteBuilder = (
        Int, Data, UUID, @escaping () -> Void, @escaping () -> Void,
        @escaping () -> Void
    ) -> NavigationWrite?

    private func enqueueNavigationClearGroup(makeWrite: RideGroupWriteBuilder) -> Bool {
        let payloads = [
            Data(), Data(WatchRidePacketEncoderV1.navigationIdlePacket.utf8)
        ]
        // Only one live clear per connection is admitted. Its matched ACK
        // covers any identical clear coalesced while waiting for that receipt.
        return enqueueAcknowledgedRideApplicationGroup(
            commandType: .navigationClear,
            payloads: payloads,
            completionHandlers: [{ [weak self] in
                self?.pendingNavigationClear = nil
            }, {}],
            dropHandlers: [{ [weak self] in
                guard self?.pendingNavigationClear != nil else { return }
                self?.recoverFromRideApplicationFailure("navigation clear was dropped")
            }, {}],
            failureHandlers: [{}, {}],
            makeWrite: makeWrite
        )
    }

    private func enqueueAcknowledgedRideApplicationGroup(
        commandType: RideBLEApplicationCommandTypeV1,
        payloads: [Data],
        completionHandlers: [() -> Void],
        dropHandlers: [() -> Void],
        failureHandlers: [() -> Void],
        makeWrite: (
            _ memberIndex: Int,
            _ wrappedPayload: Data,
            _ commandID: UUID,
            _ onDispatch: @escaping () -> Void,
            _ onDrop: @escaping () -> Void,
            _ onFailure: @escaping () -> Void
        ) -> NavigationWrite?
    ) -> Bool {
        guard supportsRideDeliveryAcknowledgement,
              !payloads.isEmpty,
              payloads.count <= RideBLEGeneratedProtocolV1
                .maximumApplicationGroupMembers,
              completionHandlers.count == payloads.count,
              dropHandlers.count == payloads.count,
              failureHandlers.count == payloads.count else {
            return false
        }

        nextRideDeliveryStateGeneration &+= 1
        if nextRideDeliveryStateGeneration == 0 {
            nextRideDeliveryStateGeneration = 1
        }
        let commandID = UUID()
        let stateGeneration = nextRideDeliveryStateGeneration
        let connectionGeneration = rideDeliveryConnectionGeneration
        let pending = PendingRideBLEApplicationDelivery(
            commandID: commandID,
            commandType: commandType,
            stateGeneration: stateGeneration,
            connectionGeneration: connectionGeneration,
            memberCount: payloads.count,
            completionHandlers: completionHandlers,
            dropHandlers: dropHandlers,
            failureHandlers: failureHandlers
        )
        var writes: [NavigationWrite] = []
        writes.reserveCapacity(payloads.count)
        for (index, payload) in payloads.enumerated() {
            guard let wrapped = RideBLEApplicationCommandEnvelopeV1(
                commandType: commandType,
                memberIndex: UInt8(index),
                memberCount: UInt8(payloads.count),
                commandID: commandID,
                stateGeneration: stateGeneration,
                payload: payload
            ).encoded(),
            let write = makeWrite(
                index,
                wrapped,
                commandID,
                { [weak self] in
                    self?.noteRideApplicationMemberDispatched(
                        commandID: commandID,
                        memberIndex: index
                    )
                },
                { [weak self] in
                    self?.finishRideApplicationDelivery(
                        commandID: commandID,
                        outcome: .dropped
                    )
                },
                { [weak self] in
                    self?.finishRideApplicationDelivery(
                        commandID: commandID,
                        outcome: .transportFailure(
                            reason: "critical command ATT failure",
                            failureReason: .applicationRejected
                        )
                    )
                }
            ) else {
                return false
            }
            var guardedWrite = write
            guardedWrite.isStillValid = { [weak pending] in
                pending.map { !$0.isFinished } ?? false
            }
            writes.append(guardedWrite)
        }
        pending.writes = writes
        pendingRideApplicationDeliveries[commandID] = pending
        // Critical commands have their own bounded capacity in the priority
        // lane, apart from ordinary traffic, and each live command keeps its
        // share until it settles, so a sent command can always retry once.
        guard navigationWriteQueue.enqueueCriticalAtomically(
            writes,
            liveCommandIDs: Set(pendingRideApplicationDeliveries.keys)
        ) else {
            pendingRideApplicationDeliveries.removeValue(forKey: commandID)
            pending.isFinished = true
            log("Critical ride command was not admitted atomically")
            return false
        }
        diagnosticsRecorder?.record(
            category: .ble,
            event: "ride_command_admitted",
            fields: [
                "commandClass": String(commandType.rawValue),
                "members": String(payloads.count),
                "connectionGeneration": String(connectionGeneration),
            ]
        )
        if let endpoint = navigationWriteEndpoint {
            flushPendingNavigationWrites(endpoint: endpoint)
            scheduleNavigationFlushRetryIfNeeded()
        }
        return true
    }

    private enum RideApplicationDeliveryOutcome {
        case acknowledged
        case dropped
        /// Carries the caller's diagnosis: the recovery it starts is the only
        /// one that takes effect, because it clears navigation readiness.
        case transportFailure(
            reason: String,
            failureReason: RideBLETransportFailureReasonV1
        )
    }

    private func noteRideApplicationMemberDispatched(
        commandID: UUID,
        memberIndex: Int
    ) {
        guard let pending = pendingRideApplicationDeliveries[commandID],
              !pending.isFinished,
              pending.connectionGeneration == rideDeliveryConnectionGeneration,
              memberIndex >= 0,
              memberIndex < pending.memberCount else { return }
        pending.physicallyDispatchedMembers.insert(memberIndex)
        guard pending.physicallyDispatchedMembers.count ==
                pending.memberCount else { return }
        pending.physicallyCompletedAtUptime =
            ProcessInfo.processInfo.systemUptime
        startRideApplicationAcknowledgementTimer(for: pending)
    }

    private func startRideApplicationAcknowledgementTimer(
        for pending: PendingRideBLEApplicationDelivery
    ) {
        pending.acknowledgementTimer?.invalidate()
        _ = reduceRideTransport(.writerChanged(
            generation: rideTransportStateMachine.generation,
            state: .waitingForApplicationAcknowledgement(
                commandID: pending.commandID
            )
        ))
        let commandID = pending.commandID
        let connectionGeneration = pending.connectionGeneration
        pending.acknowledgementTimer = Timer.scheduledOnMainActor(
            withTimeInterval: rideApplicationAcknowledgementTimeout,
            repeats: false
        ) { [weak self] _ in
            guard let self,
                  let current = self.pendingRideApplicationDeliveries[commandID],
                  !current.isFinished,
                  current.connectionGeneration == connectionGeneration,
                  self.rideDeliveryConnectionGeneration == connectionGeneration else {
                return
            }
            current.acknowledgementTimer = nil
            switch RideBLEApplicationRetryPolicyV1.timeoutAction(
                completedRetries: current.retryCount
            ) {
            case .retry:
                if self.pendingATTWrite?.applicationCommandID == commandID {
                    // CoreBluetooth does not include a write ID in its
                    // callback. Do not issue a same-generation retry that a
                    // late callback could complete incorrectly; reconnect and
                    // regenerate the complete logical state instead.
                    self.finishRideApplicationDelivery(
                        commandID: commandID,
                        outcome: .transportFailure(
                            reason: "ATT callback and application acknowledgement were both lost",
                            failureReason: .attTimeout
                        )
                    )
                    return
                }
                current.retryCount = 1
                current.physicallyDispatchedMembers.removeAll()
                current.physicallyCompletedAtUptime = nil
                self.diagnosticsRecorder?.record(
                    level: .warning,
                    category: .ble,
                    event: "ride_command_ack_retry",
                    fields: [
                        "commandClass": String(current.commandType.rawValue),
                        "members": String(current.memberCount),
                    ]
                )
                // Every write waited behind this acknowledgement, so newer
                // traffic may fill the lane. The command still holds its
                // critical share, and the device ordered it before all of that
                // traffic: the retry goes to the head of the lane.
                guard self.navigationWriteQueue.enqueueCriticalAtomically(
                    current.writes,
                    atHead: true,
                    liveCommandIDs: Set(self.pendingRideApplicationDeliveries.keys)
                ) else {
                    self.finishRideApplicationDelivery(
                        commandID: commandID,
                        outcome: .transportFailure(
                            reason: "critical retry admission failed",
                            failureReason: .criticalAdmissionFailed
                        )
                    )
                    return
                }
                if let endpoint = self.navigationWriteEndpoint {
                    self.flushPendingNavigationWrites(endpoint: endpoint)
                    self.scheduleNavigationFlushRetryIfNeeded()
                }
            case .recoverTransport:
                self.finishRideApplicationDelivery(
                    commandID: commandID,
                    outcome: .transportFailure(
                        reason: "application acknowledgement timed out",
                        failureReason: .applicationTimeout
                    )
                )
            }
        }
    }

    private func finishRideApplicationDelivery(
        commandID: UUID,
        outcome: RideApplicationDeliveryOutcome
    ) {
        guard let pending = pendingRideApplicationDeliveries
                .removeValue(forKey: commandID),
              !pending.isFinished else { return }
        pending.isFinished = true
        pending.acknowledgementTimer?.invalidate()
        pending.acknowledgementTimer = nil
        switch outcome {
        case .acknowledged:
            pending.completionHandlers.forEach { $0() }
        case .dropped:
            pending.dropHandlers.forEach { $0() }
        case let .transportFailure(reason, failureReason):
            // The shared owner retires every sibling before external callbacks
            // or queue flushing. ATT success alone never completes the group.
            recoverFromRideApplicationFailure(
                reason,
                failureReason: failureReason
            )
            pending.failureHandlers.forEach { $0() }
        }
        if pendingRideApplicationDeliveries.isEmpty,
           pendingATTWrite == nil,
           rideTransportStateMachine.acceptsWriterCallbacks {
            _ = reduceRideTransport(.writerChanged(
                generation: rideTransportStateMachine.generation,
                state: .idle
            ))
        }
    }

    private func cancelPendingRideApplicationDeliveries(
        notifyFailure: Bool
    ) {
        let pending = Array(pendingRideApplicationDeliveries.values)
        pendingRideApplicationDeliveries.removeAll()
        for delivery in pending where !delivery.isFinished {
            delivery.isFinished = true
            delivery.acknowledgementTimer?.invalidate()
            delivery.acknowledgementTimer = nil
            if notifyFailure {
                delivery.failureHandlers.forEach { $0() }
            }
        }
    }

    private func advanceRideDeliveryConnectionGeneration(
        notifyFailure: Bool
    ) {
        rideDeliveryConnectionGeneration &+= 1
        if rideDeliveryConnectionGeneration == 0 {
            rideDeliveryConnectionGeneration = 1
        }
        cancelPendingRideApplicationDeliveries(
            notifyFailure: notifyFailure
        )
        // A marker still queued, in flight or awaiting a retry left with its
        // link: the queue and ATT handlers are cleared without callbacks.
        if let marker = diagnosticsIssueMarkerDelivery {
            settleDiagnosticsIssueMarker(sequence: marker.sequence, state: .notDelivered)
        }
    }

    private var isWaitingForRideApplicationAcknowledgement: Bool {
        pendingRideApplicationDeliveries.values.contains { pending in
            !pending.isFinished &&
                pending.physicallyDispatchedMembers.count == pending.memberCount
        }
    }

    private func recoverFromRideApplicationFailure(
        _ reason: String,
        failureReason: RideBLETransportFailureReasonV1 =
            .applicationRejected
    ) {
        guard isNavigationReady else { return }
        isNavigationReady = false
        _ = reduceRideTransport(.failed(
            generation: rideTransportStateMachine.generation,
            reason: failureReason
        ))
        log("Critical ride delivery failed: \(reason); reconnecting")
        diagnosticsRecorder?.record(
            level: .warning,
            category: .ble,
            event: "ride_command_recovery",
            fields: ["reason": reason]
        )
        resetNavigationWriteResponseWait()
        cancelPendingRideApplicationDeliveries(notifyFailure: true)
        navigationFlushRetryTimer?.invalidate()
        navigationFlushRetryTimer = nil
        isNavigationReady = false
        armRideRecoveryCancellationDeadline()
        if let navigationWriteStallRecoveryForTesting {
            navigationWriteStallRecoveryForTesting()
            return
        }
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    private func workoutTelemetryWrite(
        _ frame: Data,
        navigationEndpoint: NavigationWriteEndpoint,
        coalescingKey: String,
        onWrite: (() -> Void)?,
        onDrop: (() -> Void)?,
        onWriteFailure: (() -> Void)?
    ) -> NavigationWrite? {
        if frame.first == WorkoutZoneDeviceCodecV1.frameKind {
            guard supportsWorkoutZonesV1, WorkoutZoneDeviceCodecV1.hasValidShape(frame),
                  workoutTelemetryCharacteristic != nil else { return nil }
        }
        let payload: Data
        let label: String
        let transportWrite: ((Data) -> Void)?
        let transportCanSend: (() -> Bool)?
        let transportExpectsWriteResponse: Bool?
        var transportCharacteristicUUIDString: String?

        let testEndpoint = workoutTelemetryWriteEndpointForTesting
        let characteristic = workoutTelemetryCharacteristic
        let route = WorkoutTelemetryWriteRouting.route(
            hasNativeWriteWithResponse:
                characteristic?.properties.contains(.write) == true,
            hasNativeWriteWithoutResponse:
                testEndpoint != nil ||
                characteristic?.properties.contains(.writeWithoutResponse) == true,
            navigationExpectsWriteResponse:
                navigationEndpoint.expectsWriteResponse
        )

        switch route {
        case .nativeWithResponse:
            guard let peripheral = connectedPeripheral,
                  let characteristic,
                  frame.count <= peripheral.maximumWriteValueLength(
                    for: .withResponse
                  ) else {
                return nil
            }
            payload = frame
            label = "native workout telemetry"
            transportCanSend = { [weak self] in
                self?.writeWithResponseInFlight == false
            }
            transportExpectsWriteResponse = true
            transportCharacteristicUUIDString =
                characteristic.uuid.uuidString
            transportWrite = { [weak self, weak peripheral, weak characteristic] data in
                guard let self, let peripheral, let characteristic else { return }
                self.writeDeviceData(
                    data,
                    to: characteristic,
                    on: peripheral,
                    type: .withResponse
                )
            }
        case .navigationFallback:
            var fallback = Data(
                DeviceBLEProtocol.workoutTelemetryFallbackPrefix.utf8
            )
            fallback.append(frame)
            guard fallback.count <= navigationEndpoint.maximumWriteLength else {
                return nil
            }
            payload = fallback
            label = "fallback workout telemetry"
            transportWrite = nil
            transportCanSend = nil
            transportExpectsWriteResponse = nil
            transportCharacteristicUUIDString = nil
        case .nativeWithoutResponse:
            if let testEndpoint {
                guard frame.count <= testEndpoint.maximumWriteLength else {
                    return nil
                }
                payload = frame
                label = "native workout telemetry"
                transportWrite = testEndpoint.write
                transportCanSend = testEndpoint.canSend
                transportExpectsWriteResponse = false
                transportCharacteristicUUIDString = nil
                break
            }
            guard let peripheral = connectedPeripheral,
                  let characteristic,
                  characteristic.properties.contains(.writeWithoutResponse),
                  frame.count <= peripheral.maximumWriteValueLength(
                    for: .withoutResponse
                  ) else {
                return nil
            }
            payload = frame
            label = "native workout telemetry"
            transportCanSend = { [weak peripheral] in
                peripheral?.canSendWriteWithoutResponse ?? false
            }
            transportExpectsWriteResponse = false
            transportCharacteristicUUIDString =
                characteristic.uuid.uuidString
            transportWrite = { [weak self, weak peripheral, weak characteristic] data in
                guard let self, let peripheral, let characteristic else { return }
                self.writeDeviceData(
                    data,
                    to: characteristic,
                    on: peripheral,
                    type: .withoutResponse
                )
            }
        }

        let motionClock = workoutMotionUptime
        let motion = frame.first == 4
            ? RideBLEMotionDispatch(frame: frame, enqueuedUptime: motionClock()) : nil
        let zone = frame.first == WorkoutZoneDeviceCodecV1.frameKind
            ? RideBLEZoneDispatch(frame: frame, enqueuedUptime: motionClock()) : nil
        let isFallback = route == .navigationFallback
        let prepare: (() -> Data?)? = zone.map { zone in { zone.payload(at: motionClock()) } }
            ?? motion.map { motion in {
                guard let frame = motion.payload(at: motionClock()) else { return nil }
                return isFallback ? Data(DeviceBLEProtocol.workoutTelemetryFallbackPrefix.utf8) + frame : frame
            } }
        return NavigationWrite(
            data: payload,
            label: label,
            prepareData: prepare,
            transportWrite: transportWrite,
            onWrite: onWrite,
            onDrop: onDrop,
            onWriteFailure: onWriteFailure,
            transportCanSend: transportCanSend,
            transportExpectsWriteResponse: transportExpectsWriteResponse,
            transportCharacteristicUUIDString:
                transportCharacteristicUUIDString,
            writeClass: .workoutTelemetry,
            coalescingKey: coalescingKey
        )
    }

    /// Persist and send a runtime map setting to ESP32 when supported.
    @discardableResult
    func sendSetting(id: UInt8, value: Int32,
                     synchronizeLegacyProfile: Bool = true) -> Bool {
        if (id == 12 && !supportsDisplayBrightness) ||
           (id == 11 && !supportsTapToCycle) ||
           ((id == 6 || id == 37) && !supportsContinuousCamera) ||
           (id == 15 && !supportsDisconnectedSleep) {
            return false
        }

        if id == DeviceBLEProtocol.brightnessSettingID {
            deviceBrightnessPercent = DeviceBLEProtocol.normalizedBrightnessPercent(
                Double(value)
            )
        } else if id == DeviceBLEProtocol.automaticDisplayOffSettingID {
            automaticDisplayOffEnabled = value != 0
        } else if id == DeviceBLEProtocol.displayInactivityTimeoutsSettingID {
            guard let timeouts = DeviceBLEProtocol.displayInactivityTimeouts(
                    fromSettingValue: value
                  ),
                  let dim = DisplayDimTimeout(rawValue: timeouts.dimAfterSeconds),
                  let off = DisplayOffTimeout(rawValue: timeouts.displayOffAfterSeconds) else {
                log("Invalid display inactivity timeout setting value \(value)")
                return false
            }
            displayDimTimeout = dim
            displayOffTimeout = off
        } else if id == DeviceBLEProtocol.mapPlusNavigationRotationSettingID {
            mapPlusNavigationRotationMode = value == 0 ? 0 : 1
        } else if id == DeviceBLEProtocol.friendMarkerScaleSettingID {
            friendMarkerScale = .resolved(Int(value))
        }
        if hasReceivedDeviceCapabilities,
           !supportsIndependentMapProfiles,
           !isSendingNegotiatedMapProfiles,
           synchronizeLegacyProfile,
           Self.isLegacyMapProfileSetting(id) {
            synchronizeMapPlusNavigationProfileWithMap(for: id)
        }
        saveSettings()
        if id == DeviceBLEProtocol.mapPlusNavigationRotationSettingID,
           (!hasReceivedDeviceCapabilities || !supportsMapNavigationOrientation) {
            return false
        }
        if id == DeviceBLEProtocol.automaticDisplayOffSettingID,
           (!hasReceivedDeviceCapabilities || !supportsAutomaticDisplayOff) {
            log("Automatic display-off setting not sent: connected firmware does not advertise support")
            return false
        }
        if id == DeviceBLEProtocol.displayInactivityTimeoutsSettingID,
           (!hasReceivedDeviceCapabilities ||
            !supportsDisplayInactivityTimeouts) {
            log("Display inactivity timeouts not sent: connected firmware does not advertise support")
            return false
        }
        if id == DeviceBLEProtocol.friendMarkerScaleSettingID,
           (!hasReceivedDeviceCapabilities || !supportsFriendMarkerScale) {
            log("Friend marker size saved for the iPhone map only: connected firmware does not advertise support")
            return false
        }
        if Self.isIndependentMapProfileSetting(id),
           (!hasReceivedDeviceCapabilities || !supportsIndependentMapProfiles) {
            log("Independent map setting id=\(id) not sent: connected firmware does not advertise support")
            return false
        }
        if id == DeviceBLEProtocol.mapPlusNavigationBirdsEyeViewSettingID,
            (!hasReceivedDeviceCapabilities || !supportsBirdsEyeMapNavigation) {
            log("Bird's-eye map setting not sent: connected firmware does not advertise support")
            return false
        }
        if id == DeviceBLEProtocol.mapPlusNavigationBirdsEyePerspectiveSettingID,
            (!hasReceivedDeviceCapabilities || !supportsBirdsEyeMapNavigationPerspective) {
            log("Bird's-eye perspective setting not sent: connected firmware does not advertise support")
            return false
        }
        if id == DeviceBLEProtocol.mapPlusNavigation3DBuildingsSettingID,
            (!hasReceivedDeviceCapabilities || !supports3DBuildings) {
            log("3D buildings setting not sent: connected firmware does not advertise support")
            return false
        }
        if Self.isStreetLabelSetting(id),
           (!hasReceivedDeviceCapabilities || !supportsStreetLabels) {
            log("Street-label setting id=\(id) not sent: connected firmware does not advertise support")
            return false
        }
        let deviceValue: Int32
        if id == DeviceBLEProtocol.brightnessSettingID {
            deviceValue = Int32(deviceBrightnessPercent)
        } else if id == DeviceBLEProtocol.mapPlusNavigationRotationSettingID {
            deviceValue = Int32(mapPlusNavigationRotationMode)
        } else if id == DeviceBLEProtocol.automaticDisplayOffSettingID {
            deviceValue = value == 0 ? 0 : 1
        } else if id == DeviceBLEProtocol.friendMarkerScaleSettingID {
            deviceValue = Int32(friendMarkerScale.rawValue)
        } else if id == DeviceBLEProtocol.mapPlusNavigationBirdsEyePerspectiveSettingID {
            let maximum = supportsBirdsEyeMapNavigationStrongerPerspective
                ? MapNavigationBirdsEyePerspective.maximum.rawValue
                : MapNavigationBirdsEyePerspective.strong.rawValue
            deviceValue = min(max(value, 0), Int32(maximum))
        } else if id == 9 || id == DeviceBLEProtocol.mapPlusNavigationStreetLineWidthSettingID {
            deviceValue = DeviceBLEProtocol.legacyStreetWidthBoost(
                fromAbsoluteWidth: value
            )
        } else {
            deviceValue = value
        }
        guard sendSettingPacket(id: id, value: deviceValue, label: "setting id=\(id)") else {
            log("Settings characteristic unsupported; saved local setting id=\(id), value=\(value)")
            return false
        }
        if id == DeviceBLEProtocol.automaticDisplayOffSettingID {
            hasSentAutomaticDisplayOffForConnection = true
        } else if id == DeviceBLEProtocol.displayInactivityTimeoutsSettingID {
            hasSentDisplayInactivityTimeoutsForConnection = true
        } else if id == DeviceBLEProtocol.friendMarkerScaleSettingID {
            hasSentFriendMarkerScaleForConnection = true
        }
        return true
    }

    /// Saves the shared friend-marker size, which the iPhone map uses at once,
    /// and sends it to a connected bike computer that supports it.
    @discardableResult
    func setFriendMarkerScale(_ scale: FriendMarkerScale) -> Bool {
        sendSetting(
            id: DeviceBLEProtocol.friendMarkerScaleSettingID,
            value: Int32(scale.rawValue)
        )
    }

    func sendStreetLabelDensity(for screen: DeviceScreen) {
        let settingID: UInt8
        let enabled: Bool
        let density: Int
        switch screen {
        case .map:
            settingID = DeviceBLEProtocol.mapLabelDensitySettingID
            enabled = mapLabelsEnabled
            density = mapLabelDensity
        case .mapPlusNavigation:
            settingID = DeviceBLEProtocol.mapPlusNavigationLabelDensitySettingID
            enabled = mapPlusNavigationLabelsEnabled
            density = mapPlusNavigationLabelDensity
        case .navigation, .rideStats, .batteryStatus, .worldRadio, .elevation:
            return
        }
        sendSetting(
            id: settingID,
            value: DeviceBLEProtocol.effectiveStreetLabelDensity(
                enabled: enabled,
                density: density
            )
        )
    }

    @discardableResult
    private func sendSettingPacket(id: UInt8, value: Int32, label: String) -> Bool {
        guard isConnected, isNavigationReady else { return false }
        settingWriteGeneration &+= 1
        latestSettingWriteGenerations[id] = settingWriteGeneration
        return sendSettingPacketAttempt(
            id: id,
            value: value,
            label: label,
            generation: settingWriteGeneration,
            attempt: 1,
            connectionGeneration: rideDeliveryConnectionGeneration
        )
    }

    private func sendSettingPacketAttempt(
        id: UInt8,
        value: Int32,
        label: String,
        generation: UInt64,
        attempt: Int,
        connectionGeneration: UInt64
    ) -> Bool {
        var data = Data()
        data.append(id)
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }

        var fallback = Data(DeviceBLEProtocol.settingsFallbackPrefix.utf8)
        fallback.append(data)

        let coalescingKey: String?
        if id == DeviceBLEProtocol.automaticDisplayOffSettingID {
            coalescingKey = DeviceBLEProtocol
                .automaticDisplayOffSettingCoalescingKey
        } else if id == DeviceBLEProtocol.displayInactivityTimeoutsSettingID {
            coalescingKey = DeviceBLEProtocol
                .displayInactivityTimeoutsSettingCoalescingKey
        } else if id == DeviceBLEProtocol.friendMarkerScaleSettingID {
            coalescingKey = DeviceBLEProtocol.friendMarkerScaleSettingCoalescingKey
        } else {
            coalescingKey = nil
        }
        let onDrop: (() -> Void)?
        if id == DeviceBLEProtocol.automaticDisplayOffSettingID {
            onDrop = { [weak self] in
                guard let self else { return }
                self.hasSentAutomaticDisplayOffForConnection = false
                self.log("Automatic display-off setting was dropped before transmission")
            }
        } else if id == DeviceBLEProtocol.displayInactivityTimeoutsSettingID {
            onDrop = { [weak self] in
                guard let self else { return }
                self.hasSentDisplayInactivityTimeoutsForConnection = false
                self.log("Display inactivity timeouts were dropped before transmission")
            }
        } else if id == DeviceBLEProtocol.friendMarkerScaleSettingID {
            onDrop = { [weak self] in
                guard let self else { return }
                self.hasSentFriendMarkerScaleForConnection = false
                self.log("Friend marker size was dropped before transmission")
            }
        } else if id == DeviceLocalTime.settingID {
            onDrop = { [weak self] in
                guard let self else { return }
                self.lastSentLocalTimeSetting = nil
                self.log("Local time was dropped before transmission")
            }
        } else if id == RideBLEGeneratedProtocolV1.deviceLanguageSettingID {
            onDrop = { [weak self] in
                guard let self else { return }
                self.lastSentDeviceLanguage = nil
                self.log("Device language was dropped before transmission")
            }
        } else {
            onDrop = nil
        }
        // A setting is device state, not a replaceable snapshot: a write that
        // fails at the ATT layer (e.g. while a chunked status reply holds the
        // device's BLE buffers) would otherwise leave the device on the old
        // value until the next connection. Setting 5 is the one-shot reboot
        // command, which is never repeated.
        let onWriteFailure: (() -> Void)? = id == 5 ? nil : { [weak self] in
            self?.retrySettingPacket(
                id: id,
                value: value,
                label: label,
                generation: generation,
                failedAttempt: attempt,
                connectionGeneration: connectionGeneration
            )
        }

        return DevicePacketRouting.sendPreferredThenFallback(
            preferred: {
                sendNativeMapTransferPacket(
                    data,
                    label: label,
                    coalescingKey: coalescingKey,
                    onDrop: onDrop,
                    onWriteFailure: onWriteFailure
                )
            },
            fallback: {
                guard fallback.count <= (navigationWriteEndpoint?.maximumWriteLength ?? 0) else {
                    log("Cannot send \(label): write limit exceeded")
                    return false
                }
                return sendFallbackMapPacket(
                    fallback,
                    label: label,
                    coalescingKey: coalescingKey,
                    onDrop: onDrop,
                    onWriteFailure: onWriteFailure
                )
            }
        )
    }

    private func retrySettingPacket(
        id: UInt8,
        value: Int32,
        label: String,
        generation: UInt64,
        failedAttempt: Int,
        connectionGeneration: UInt64
    ) {
        guard failedAttempt < SettingWriteRetryPolicy.maximumAttemptCount else {
            log("\(label) not delivered after \(failedAttempt) failed writes")
            return
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + settingWriteRetryDelay
        ) { [weak self] in
            // Resend only the latest value, on the link whose write failed.
            guard let self,
                  self.latestSettingWriteGenerations[id] == generation,
                  self.isConnected,
                  self.isNavigationReady,
                  self.rideDeliveryConnectionGeneration == connectionGeneration else { return }
            self.log("Retrying \(label) after a failed write")
            _ = self.sendSettingPacketAttempt(
                id: id,
                value: value,
                label: label,
                generation: generation,
                attempt: failedAttempt + 1,
                connectionGeneration: connectionGeneration
            )
        }
    }

#if canImport(UIKit) && !HOST_TESTING
    private func sendPhoneBatteryStatus(force: Bool = false) {
        guard isConnected,
              isNavigationReady,
              hasReceivedDeviceCapabilities,
              supportsBatteryStatusScreen,
              let percentage = DeviceBLEProtocol.phoneBatteryPercentage(
                from: UIDevice.current.batteryLevel
              ) else {
            return
        }

        if (force || percentage != lastSentPhoneBatteryPercent),
           sendSettingPacket(
            id: DeviceBLEProtocol.phoneBatteryLevelSettingID,
            value: percentage,
            label: "phone battery level"
           ) {
            lastSentPhoneBatteryPercent = percentage
        }

        let isCharging = UIDevice.current.batteryState == .charging
        if (force || isCharging != lastSentPhoneBatteryCharging),
           sendSettingPacket(
            id: DeviceBLEProtocol.phoneBatteryChargingSettingID,
            value: DeviceBLEProtocol.phoneBatteryChargingValue(
                isCharging: isCharging
            ),
            label: "phone charging state"
           ) {
            lastSentPhoneBatteryCharging = isCharging
        }
    }
#else
    private func sendPhoneBatteryStatus(force: Bool = false) {}
#endif

    func setNavigationBatterySaving(_ enabled: Bool) {
        guard navigationBatterySaving != nil else { return }
        if sendSetting(id: RideBLEGeneratedProtocolV1.navigationBatterySavingSettingID,
                       value: enabled ? 1 : 0) {
            navigationBatterySaving = enabled
        }
    }

    func setMapTheme(_ theme: RideBLEMapThemeV1) {
        guard mapTheme != nil else { return }
        if sendSetting(id: RideBLEGeneratedProtocolV1.mapThemeSettingID,
                       value: Int32(theme.rawValue)) {
            mapTheme = theme
        }
    }

    private static func isLegacyMapProfileSetting(_ id: UInt8) -> Bool {
        id == 1 || id == 2 || id == 3 || id == 7 || id == 8 || id == 9 || id == 10
    }

    private static func isIndependentMapProfileSetting(_ id: UInt8) -> Bool {
        (id >= DeviceBLEProtocol.mapPlusNavigationMinPolygonSizeSettingID &&
            id <= DeviceBLEProtocol.mapPlusNavigationPositionMarkerScaleSettingID) ||
            (id >= DeviceBLEProtocol.mapPlusNavigationLabelDensitySettingID &&
                id <= DeviceBLEProtocol.mapPlusNavigationLabelOrientationSettingID) ||
            id == DeviceBLEProtocol.mapPlusNavigationRotationSettingID
    }

    private static func isStreetLabelSetting(_ id: UInt8) -> Bool {
        id >= DeviceBLEProtocol.mapLabelDensitySettingID &&
            id <= DeviceBLEProtocol.mapPlusNavigationLabelOrientationSettingID
    }

    private func synchronizeMapPlusNavigationProfileWithMap(for settingID: UInt8) {
        switch settingID {
        case 1:
            mapPlusNavigationMinPolygonSize = minPolygonSize
        case 2:
            mapPlusNavigationDetailLevel = detailLevel
        case 3:
            mapPlusNavigationRouteLineWidth = routeLineWidth
        case 7:
            mapPlusNavigationZoomLevel = zoomLevel
        case 8:
            mapPlusNavigationShowBuildings = showBuildings
            mapPlusNavigationShowGreenSpace = showGreenSpace
            mapPlusNavigationShowPaths = showPaths
            mapPlusNavigationShowTracks = showTracks
            mapPlusNavigationShowMajorRoads = showMajorRoads
            mapPlusNavigationShowLocalStreets = showLocalStreets
            mapPlusNavigationShowServiceRoads = showServiceRoads
            mapPlusNavigationShowWater = showWater
            mapPlusNavigationShowRailways = showRailways
            mapPlusNavigationShowOtherAreas = showOtherAreas
            mapPlusNavigationShowContours = showContours
        case 9:
            mapPlusNavigationStreetLineWidth = streetLineWidth
        case 10:
            mapPlusNavigationPositionMarkerScale = positionMarkerScale
        default:
            break
        }
    }

    private func sendMapProfilesAfterCapabilityNegotiation() {
        guard isConnected,
              isNavigationReady,
              hasReceivedDeviceCapabilities else { return }

        // Once the atomic screen document is negotiated it is the canonical
        // source for every per-instance map profile. Replaying the app's old
        // singleton values here would overwrite the primary Map and Map +
        // Navigation instances through the firmware's legacy adapter.
        guard DeviceScreenSettingsTransportPolicy.usesLegacySettings(
            supportsScreenConfiguration: supportsScreenConfiguration
        ) else {
            hasSentMapProfileForConnection = true
            hasSentMapNavigationProfileForConnection = true
            return
        }

        let shouldSendMap = !hasSentMapProfileForConnection
        let shouldSendMapNavigation = supportsIndependentMapProfiles &&
            !hasSentMapNavigationProfileForConnection
        guard shouldSendMap || shouldSendMapNavigation else { return }

        isSendingNegotiatedMapProfiles = true
        defer { isSendingNegotiatedMapProfiles = false }

        // The first independent packet switches new firmware out of legacy
        // mirroring mode before the Map profile's legacy IDs arrive.
        if shouldSendMapNavigation {
            hasSentMapNavigationProfileForConnection = true
            sendVisibilityMask(for: .mapPlusNavigation)
            sendSetting(id: DeviceBLEProtocol.mapPlusNavigationMinPolygonSizeSettingID,
                        value: Int32(mapPlusNavigationMinPolygonSize))
            sendSetting(id: DeviceBLEProtocol.mapPlusNavigationDetailLevelSettingID,
                        value: Int32(mapPlusNavigationDetailLevel))
            sendSetting(id: DeviceBLEProtocol.mapPlusNavigationRouteLineWidthSettingID,
                        value: Int32(mapPlusNavigationRouteLineWidth))
            sendSetting(id: DeviceBLEProtocol.mapPlusNavigationStreetLineWidthSettingID,
                        value: Int32(mapPlusNavigationStreetLineWidth))
            sendSetting(id: DeviceBLEProtocol.mapPlusNavigationPositionMarkerScaleSettingID,
                        value: Int32(mapPlusNavigationPositionMarkerScale))
            sendSetting(id: DeviceBLEProtocol.mapPlusNavigationZoomLevelSettingID,
                        value: Int32(mapPlusNavigationZoomLevel))
            if supportsBirdsEyeMapNavigation {
                sendSetting(
                    id: DeviceBLEProtocol.mapPlusNavigationBirdsEyeViewSettingID,
                    value: mapPlusNavigationBirdsEyeViewEnabled ? 1 : 0
                )
            }
            if supportsBirdsEyeMapNavigationPerspective {
                sendSetting(
                    id: DeviceBLEProtocol.mapPlusNavigationBirdsEyePerspectiveSettingID,
                    value: Int32(mapPlusNavigationBirdsEyePerspective.rawValue)
                )
            }
            if supportsStreetLabels {
                sendStreetLabelDensity(for: .mapPlusNavigation)
                sendSetting(id: DeviceBLEProtocol.mapPlusNavigationLabelLanguageModeSettingID,
                            value: Int32(mapPlusNavigationLabelLanguageMode))
                sendSetting(id: DeviceBLEProtocol.mapPlusNavigationLabelTextSizeSettingID,
                            value: Int32(mapPlusNavigationLabelTextSize))
                sendSetting(id: DeviceBLEProtocol.mapPlusNavigationLabelOrientationSettingID,
                            value: Int32(mapPlusNavigationLabelOrientation))
            }
            if supports3DBuildings {
                sendSetting(
                    id: DeviceBLEProtocol.mapPlusNavigation3DBuildingsSettingID,
                    value: mapPlusNavigation3DBuildingsEnabled ? 1 : 0
                )
            }
            if supportsMapNavigationOrientation {
                sendSetting(id: DeviceBLEProtocol.mapPlusNavigationRotationSettingID,
                            value: Int32(mapPlusNavigationRotationMode))
            }
        }

        if shouldSendMap {
            hasSentMapProfileForConnection = true
            sendSetting(id: 6, value: Int32(mapRotationMode))
            sendVisibilityMask(for: .map)
            sendSetting(id: 1, value: Int32(minPolygonSize))
            sendSetting(id: 2, value: Int32(detailLevel))
            sendSetting(id: 3, value: Int32(routeLineWidth))
            sendSetting(id: 9, value: Int32(streetLineWidth))
            sendSetting(id: 10, value: Int32(positionMarkerScale))
            sendSetting(id: 7, value: Int32(zoomLevel))
            if supportsStreetLabels {
                sendStreetLabelDensity(for: .map)
                sendSetting(id: DeviceBLEProtocol.mapLabelLanguageModeSettingID,
                            value: Int32(mapLabelLanguageMode))
                sendSetting(id: DeviceBLEProtocol.mapLabelTextSizeSettingID,
                            value: Int32(mapLabelTextSize))
                sendSetting(id: DeviceBLEProtocol.mapLabelOrientationSettingID,
                            value: Int32(mapLabelOrientation))
            }
        }
    }

    func useDeviceCapabilitiesFallback() {
        guard isConnected, isNavigationReady, !hasReceivedDeviceCapabilities else { return }
        capabilitiesAreProvisional = true
        supportsAutomaticDisplayOff = false
        supportsDisplayInactivityTimeouts = false
        supportsIndependentMapProfiles = false
        supportsExtendedMapVisibility = false
        supportsBirdsEyeMapNavigation = false
        supportsBirdsEyeMapNavigationPerspective = false
        supportsBirdsEyeMapNavigationStrongerPerspective = false
        supportsBatteryStatusScreen = false
        supportsDestinationPicker = false
        supportsStreetLabels = false
        supports3DBuildings = false
        supportsMapPois = false
        supportsMapNavigationOrientation = false
        navigationBatterySaving = nil
        mapTheme = nil
        supportsTerrainExperiments = false
        supportsNavigation3DTerrain = false
        supportsFineHillshade = false
        supportsTopographicContours = false
        supportsGroupRiders = false
        supportsFriendMarkerScale = false
        supportsClockScreen = false
        supportsRouteElevation = false
        supportsRouteReferenceTrack = false
        supportsScreenActivation = false
        supportsDeviceLanguage = false
        deviceLanguageRecord = nil
        supportsRideAutomation = false
        supportsExplicitInvalidGPSHeading = false
        supportsScopedWatchController = false
        watchControllerIDHex = nil
        hasReceivedWatchControllerStatus = false
        supportsRemoteDeviceDebug = false
        supportsGPSPositionQualityV1 = false
        supportsRendererDiagnostics = false
        supportsRendererBenchmarkSample = false
        supportsRideDiagnostics = false
        supportsDetailedRideDiagnostics = false
        diagnosticsCaptureStatus = nil
        diagnosticsLiveTail = nil
        supportsRideDeliveryAcknowledgement = false
        firmwareAdvertisesWorldRadio = false
        supportsScreenConfiguration = false
        supportsWatchGPSMotionEvidenceV1 = false
        supportsWorkoutZonesV1 = false
        workoutZoneSequence = 0
        cancelPendingRideApplicationDeliveries(notifyFailure: true)
        rendererDiagnosticsChunks.reset()
        rendererDiagnosticsSnapshotJSON = nil
        rendererDiagnosticsStatus = "unsupported"
        updateWorkoutTelemetryCapability(false)
        nextDestinationCatalogTransferID = 1
        hasReceivedDeviceCapabilities = true
        _ = reduceRideTransport(.capabilitiesAccepted(
            generation: rideTransportStateMachine.generation,
            schemaVersion: 1
        ))
        retryPendingNavigationClear()
        // Baseline settings can run now, but silence is not a capability
        // response. Keep the workout relay gated until a valid reply arrives.
        scheduleCapabilityRecovery(after: 2)
        log("Device capabilities unavailable; using baseline feature visibility")
        sendScreenSettingsAfterCapabilityNegotiation()
        sendMapProfilesAfterCapabilityNegotiation()
    }
    
    /// Send feature visibility bitmask
    func sendVisibilityMask() {
        sendVisibilityMask(for: .map, synchronizeLegacyProfile: false)
    }

    func sendVisibilityMask(for screen: DeviceScreen,
                            synchronizeLegacyProfile: Bool = true) {
        var mask: Int32 = 0
        let settingID: UInt8

        switch screen {
        case .map:
            if showBuildings { mask |= (1 << 0) }
            if showGreenSpace { mask |= (1 << 1) }
            if showPaths || (!supportsExtendedMapVisibility && showTracks) { mask |= (1 << 2) }
            if showMajorRoads { mask |= (1 << 3) }
            if showLocalStreets || (!supportsExtendedMapVisibility && showServiceRoads) { mask |= (1 << 4) }
            if showWater { mask |= (1 << 5) }
            if showRailways { mask |= (1 << 6) }
            if showOtherAreas { mask |= (1 << 7) }
            if showRouteOverlay { mask |= (1 << 8) }
            if showCurrentPosition { mask |= (1 << 9) }
            if supportsExtendedMapVisibility {
                if showServiceRoads { mask |= DeviceBLEProtocol.serviceRoadsVisibilityMask }
                if showTracks { mask |= DeviceBLEProtocol.tracksVisibilityMask }
                mask |= DeviceBLEProtocol.extendedVisibilityMarker
            }
            if topographicContoursAvailable && showContours {
                mask |= DeviceBLEProtocol.contoursVisibilityMask
            }
            if supportsMapPois {
                if showPOIShops { mask |= DeviceBLEProtocol.poiShopsVisibilityMask }
                if showPOIRestaurantsAndCafes {
                    mask |= DeviceBLEProtocol.poiRestaurantsAndCafesVisibilityMask
                }
                if showPOIPublicToilets {
                    mask |= DeviceBLEProtocol.poiPublicToiletsVisibilityMask
                }
                if showPOIGasStations {
                    mask |= DeviceBLEProtocol.poiGasStationsVisibilityMask
                }
                if showPOIBicycleServices {
                    mask |= DeviceBLEProtocol.poiBicycleServicesVisibilityMask
                }
            }
            settingID = 8
        case .mapPlusNavigation:
            if mapPlusNavigationShowBuildings { mask |= (1 << 0) }
            if mapPlusNavigationShowGreenSpace { mask |= (1 << 1) }
            if mapPlusNavigationShowPaths || (!supportsExtendedMapVisibility && mapPlusNavigationShowTracks) { mask |= (1 << 2) }
            if mapPlusNavigationShowMajorRoads { mask |= (1 << 3) }
            if mapPlusNavigationShowLocalStreets || (!supportsExtendedMapVisibility && mapPlusNavigationShowServiceRoads) { mask |= (1 << 4) }
            if mapPlusNavigationShowWater { mask |= (1 << 5) }
            if mapPlusNavigationShowRailways { mask |= (1 << 6) }
            if mapPlusNavigationShowOtherAreas { mask |= (1 << 7) }
            if supportsExtendedMapVisibility {
                if mapPlusNavigationShowServiceRoads { mask |= DeviceBLEProtocol.serviceRoadsVisibilityMask }
                if mapPlusNavigationShowTracks { mask |= DeviceBLEProtocol.tracksVisibilityMask }
                mask |= DeviceBLEProtocol.extendedVisibilityMarker
            }
            if topographicContoursAvailable && mapPlusNavigationShowContours {
                mask |= DeviceBLEProtocol.contoursVisibilityMask
            }
            if supportsMapPois {
                if mapPlusNavigationShowPOIShops {
                    mask |= DeviceBLEProtocol.poiShopsVisibilityMask
                }
                if mapPlusNavigationShowPOIRestaurantsAndCafes {
                    mask |= DeviceBLEProtocol.poiRestaurantsAndCafesVisibilityMask
                }
                if mapPlusNavigationShowPOIPublicToilets {
                    mask |= DeviceBLEProtocol.poiPublicToiletsVisibilityMask
                }
                if mapPlusNavigationShowPOIGasStations {
                    mask |= DeviceBLEProtocol.poiGasStationsVisibilityMask
                }
                if mapPlusNavigationShowPOIBicycleServices {
                    mask |= DeviceBLEProtocol.poiBicycleServicesVisibilityMask
                }
            }
            settingID = DeviceBLEProtocol.mapPlusNavigationVisibilityMaskSettingID
        case .navigation, .rideStats, .batteryStatus, .worldRadio, .elevation:
            return
        }

        sendSetting(id: settingID, value: mask,
                    synchronizeLegacyProfile: synchronizeLegacyProfile)
    }

    func isDeviceScreenEnabled(_ screen: DeviceScreen) -> Bool {
        effectiveEnabledDeviceScreensMask & screen.bit != 0
    }

    func isOnlyEnabledDeviceScreen(_ screen: DeviceScreen) -> Bool {
        guard isDeviceScreenEnabled(screen) else { return false }
        return availableDeviceScreens.filter { isDeviceScreenEnabled($0) }.count == 1
    }

    func setDeviceScreen(_ screen: DeviceScreen, enabled: Bool) {
        guard availableDeviceScreens.contains(screen) else { return }

        var mask = effectiveEnabledDeviceScreensMask
        if !supportsBatteryStatusScreen {
            mask |= enabledDeviceScreensMask & DeviceScreen.batteryStatus.bit
        }
        if !supportsRouteElevation {
            mask |= enabledDeviceScreensMask & DeviceScreen.elevation.bit
        }
        if enabled {
            mask |= screen.bit
        } else {
            let candidateMask = mask & ~screen.bit
            guard candidateMask != 0 else { return }
            mask = candidateMask
        }

        let oldDefault = defaultDeviceScreen
        enabledDeviceScreensMask = DeviceScreen.normalizedMask(mask)
        defaultDeviceScreen = DeviceScreen.fallbackDefault(
            for: defaultDeviceScreen.rawValue,
            mask: enabledDeviceScreensMask
        )
        sendEnabledDeviceScreensMask()
        if defaultDeviceScreen != oldDefault {
            sendDefaultDeviceScreen()
        }
    }

    var enabledDeviceScreens: [DeviceScreen] {
        availableDeviceScreens.filter { isDeviceScreenEnabled($0) }
    }

    var availableDeviceScreens: [DeviceScreen] {
        DeviceScreen.displayOrder.filter { supportedDeviceScreensMask & $0.bit != 0 }
    }

    var effectiveDefaultDeviceScreen: DeviceScreen {
        DeviceScreen.fallbackDefault(
            for: defaultDeviceScreen.rawValue,
            mask: effectiveEnabledDeviceScreensMask,
            supportedMask: supportedDeviceScreensMask
        )
    }

    func sendEnabledDeviceScreensMask() {
        enabledDeviceScreensMask = DeviceScreen.normalizedMask(enabledDeviceScreensMask)
        defaultDeviceScreen = DeviceScreen.fallbackDefault(
            for: defaultDeviceScreen.rawValue,
            mask: enabledDeviceScreensMask
        )
        var outgoingMask = Int32(effectiveEnabledDeviceScreensMask)
        // The marker makes radio firmware apply the omitted World Radio bit,
        // turning off a radio screen enabled by an earlier app.
        if supportsBatteryStatusScreen || firmwareAdvertisesWorldRadio || supportsRouteElevation {
            outgoingMask |= DeviceBLEProtocol.currentScreenMaskMarker
        }
        sendSetting(id: DeviceBLEProtocol.enabledScreensSettingID,
                    value: outgoingMask)
    }

    func sendDefaultDeviceScreen() {
        defaultDeviceScreen = DeviceScreen.fallbackDefault(
            for: defaultDeviceScreen.rawValue,
            mask: enabledDeviceScreensMask
        )
        sendSetting(id: DeviceBLEProtocol.defaultScreenSettingID,
                    value: Int32(effectiveDefaultDeviceScreen.rawValue))
    }

    private var supportedDeviceScreensMask: Int {
        guard hasReceivedDeviceCapabilities else { return DeviceScreen.appScreensMask }
        var mask = DeviceScreen.legacyScreensMask
        if supportsBatteryStatusScreen {
            mask |= DeviceScreen.batteryStatus.bit
        }
        if supportsRouteElevation {
            mask |= DeviceScreen.elevation.bit
        }
        return mask
    }

    private var effectiveEnabledDeviceScreensMask: Int {
        DeviceScreen.normalizedMask(
            enabledDeviceScreensMask,
            supportedMask: supportedDeviceScreensMask
        )
    }

    private func sendScreenSettingsAfterCapabilityNegotiation() {
        sendAutomaticDisplayOffSettingAfterCapabilityNegotiation()
        sendDisplayInactivityTimeoutsAfterCapabilityNegotiation()
        sendFriendMarkerScaleAfterCapabilityNegotiation()
        sendLocalTimeSettingIfNeeded()
        sendDeviceLanguageSettingIfNeeded()
        guard supportsDeviceSettings,
              hasReceivedDeviceCapabilities,
              !hasSentScreenSettingsForConnection else {
            return
        }
        hasSentScreenSettingsForConnection = true
        // Enabled/default state lives in the atomic document on new firmware.
        // Keep IDs 13/14 only for older clients and older firmware.
        guard DeviceScreenSettingsTransportPolicy.usesLegacySettings(
            supportsScreenConfiguration: supportsScreenConfiguration
        ) else { return }
        sendEnabledDeviceScreensMask()
        sendDefaultDeviceScreen()
        if supportsBatteryStatusScreen {
            sendPhoneBatteryStatus(force: true)
        }
    }

    /// Sends the phone's UTC offset and 12/24-hour style (setting 41) to
    /// firmware that draws the Clock screen: once per connection, and again
    /// whenever the value changes (travel, daylight saving, clock style).
    func sendLocalTimeSettingIfNeeded() {
        guard supportsDeviceSettings,
              hasReceivedDeviceCapabilities,
              supportsClockScreen,
              let value = localTimeSettingProvider(),
              value != lastSentLocalTimeSetting else {
            return
        }
        if sendSettingPacket(
            id: DeviceLocalTime.settingID,
            value: value,
            label: "local time"
        ) {
            lastSentLocalTimeSetting = value
        }
    }

    /// The language the Bicino should draw in: the rider's choice, else the
    /// app's own language.
    var requestedDeviceLanguage: RideBLEDeviceLanguageV1 {
        let desired = deviceLanguageOverride ?? appLanguageProvider()
        return deviceLanguageRecord?.holds(desired) == false ? .en : desired
    }

    /// Only a missing preference means “Same as app”. If an image lacks the
    /// saved choice, show the English fallback and keep the choice for images
    /// that support it again. The rider can still select “Same as app”.
    var deviceLanguagePickerSelection: RideBLEDeviceLanguageV1? {
        deviceLanguageOverride == nil ? nil : requestedDeviceLanguage
    }

    /// Sends map setting 42 to firmware with the device language: once per
    /// connection after the capability exchange, and again when the app's
    /// language or the rider's choice changes. The device draws English for
    /// a language its image lacks.
    func sendDeviceLanguageSettingIfNeeded() {
        let language = requestedDeviceLanguage
        guard supportsDeviceSettings,
              hasReceivedDeviceCapabilities,
              supportsDeviceLanguage,
              language != lastSentDeviceLanguage else {
            return
        }
        if sendSettingPacket(
            id: RideBLEGeneratedProtocolV1.deviceLanguageSettingID,
            value: Int32(language.rawValue),
            label: "device language"
        ) {
            lastSentDeviceLanguage = language
            deviceLanguageRecord = deviceLanguageRecord?.applying(language)
        }
    }

    /// True while the connected Bicino's firmware predates the device
    /// language (extended bit 14). It cannot read two-part instructions, so
    /// the app does not navigate it and asks for the firmware update instead.
    var navigationRequiresFirmwareUpdate: Bool {
        DeviceLanguageNavigationGateV1.requiresFirmwareUpdate(
            hasReceivedCapabilities: hasReceivedDeviceCapabilities,
            supportsDeviceLanguage: supportsDeviceLanguage
        )
    }

    var navigationTurnsAllowed: Bool {
        deviceLanguageRecord != nil && DeviceLanguageNavigationGateV1.allowsTurns(
            hasReceivedCapabilities: hasReceivedDeviceCapabilities,
            supportsDeviceLanguage: supportsDeviceLanguage
        )
    }

    /// The letters the connected device's fonts hold.
    var deviceLetterSet: RideBLEDeviceLetterSetV1 {
        deviceLanguageRecord?.letterSet ?? .ascii
    }

    /// Foundation does not promise the time-zone and locale notifications on
    /// the main thread, so anything posted elsewhere hops there first.
    @objc nonisolated private func phoneLocalTimeDidChange(_ notification: Notification) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                sendLocalTimeSettingIfNeeded()
                sendDeviceLanguageSettingIfNeeded()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.sendLocalTimeSettingIfNeeded()
                self?.sendDeviceLanguageSettingIfNeeded()
            }
        }
    }

    /// The device keeps the size in NVS; re-sending once per connection applies
    /// a change made on the iPhone while disconnected.
    private func sendFriendMarkerScaleAfterCapabilityNegotiation() {
        guard supportsDeviceSettings,
              hasReceivedDeviceCapabilities,
              supportsFriendMarkerScale,
              !hasSentFriendMarkerScaleForConnection else {
            return
        }
        setFriendMarkerScale(friendMarkerScale)
    }

    private func sendAutomaticDisplayOffSettingAfterCapabilityNegotiation() {
        guard supportsDeviceSettings,
              hasReceivedDeviceCapabilities,
              supportsAutomaticDisplayOff,
              !hasSentAutomaticDisplayOffForConnection else {
            return
        }
        _ = sendSetting(
            id: DeviceBLEProtocol.automaticDisplayOffSettingID,
            value: automaticDisplayOffEnabled ? 1 : 0
        )
    }

    private func sendDisplayInactivityTimeoutsAfterCapabilityNegotiation() {
        guard supportsDeviceSettings,
              hasReceivedDeviceCapabilities,
              supportsDisplayInactivityTimeouts,
              !hasSentDisplayInactivityTimeoutsForConnection,
              let value = DeviceBLEProtocol.displayInactivityTimeoutsSettingValue(
                  dimAfterSeconds: displayDimTimeout.rawValue,
                  displayOffAfterSeconds: displayOffTimeout.rawValue
              ) else {
            return
        }
        _ = sendSetting(
            id: DeviceBLEProtocol.displayInactivityTimeoutsSettingID,
            value: value
        )
    }

    func sendDisplayInactivityTimeouts() {
        guard let value = DeviceBLEProtocol.displayInactivityTimeoutsSettingValue(
            dimAfterSeconds: displayDimTimeout.rawValue,
            displayOffAfterSeconds: displayOffTimeout.rawValue
        ) else {
            return
        }
        _ = sendSetting(
            id: DeviceBLEProtocol.displayInactivityTimeoutsSettingID,
            value: value
        )
    }

    @discardableResult
    func playDeviceSound(_ sound: DeviceSound, volumePercent: Double) -> Bool {
        guard supportsDeviceSounds else {
            log("Cannot play device sound: connected device does not advertise sound support")
            return false
        }

        let packet = sound.playPacket(volumePercent: volumePercent)
        let volume = packet.last ?? UInt8(DeviceSound.defaultVolumePercent)

        let label = "sound \(sound.rawValue) at \(volume)%"
        return DevicePacketRouting.sendPreferredThenFallback(
            preferred: { sendNativeMapTransferPacket(packet, label: label) },
            fallback: { sendFallbackMapPacket(packet, label: label) }
        )
    }

    @discardableResult
    func playSelectedDeviceSound() -> Bool {
        playDeviceSound(selectedDeviceSound, volumePercent: deviceSoundVolumePercent)
    }

    @discardableResult
    func sendPowerButtonHonkConfiguration() -> Bool {
        guard supportsPowerButtonHonk else {
            log("Cannot configure PWR honk: connected device does not advertise support")
            return false
        }

        let requestID: UInt32?
        if supportsPowerButtonHonkAcknowledgement {
            requestID = nextPowerButtonHonkRequestID
            nextPowerButtonHonkRequestID &+= 1
            if nextPowerButtonHonkRequestID == 0 {
                nextPowerButtonHonkRequestID = 1
            }
        } else {
            requestID = nil
        }
        let packet = selectedDeviceSound.powerButtonHonkPacket(
            enabled: isPowerButtonHonkEnabled,
            volumePercent: deviceSoundVolumePercent,
            requestID: requestID
        )
        powerButtonHonkConfigurationError = nil
        clearPendingPowerButtonHonkConfiguration()
        guard supportsPowerButtonHonkAcknowledgement else {
            let sent = routePowerButtonHonkConfiguration(packet)
            if !sent {
                reportPowerButtonHonkConfigurationFailure(
                    "PWR honk configuration could not be sent"
                )
            }
            return sent
        }

        pendingPowerButtonHonkPacket = packet
        powerButtonHonkAttempt = 0
        let sent = transmitPowerButtonHonkConfiguration(packet)
        if !sent {
            reportPowerButtonHonkConfigurationFailure(
                "PWR honk configuration could not be sent"
            )
        }
        return sent
    }

    func deviceSoundVolumeEditingChanged(_ isEditing: Bool) {
        guard !isEditing, isPowerButtonHonkEnabled else { return }
        sendPowerButtonHonkConfiguration()
    }

    private func transmitPowerButtonHonkConfiguration(_ packet: Data) -> Bool {
        let label = powerButtonHonkConfigurationLabel(packet)
        if sendNativeMapTransferPacket(packet, label: label) {
            schedulePowerButtonHonkRetry(
                for: packet,
                after: powerButtonHonkAckTimeout
            )
            return true
        }

        return sendFallbackMapPacket(
            packet,
            label: label,
            onWrite: { [weak self] in
                guard let self, self.pendingPowerButtonHonkPacket == packet else { return }
                self.schedulePowerButtonHonkRetry(
                    for: packet,
                    after: self.powerButtonHonkAckTimeout
                )
            },
            onDrop: { [weak self] in
                guard let self, self.pendingPowerButtonHonkPacket == packet else { return }
                self.reportPowerButtonHonkConfigurationFailure(
                    "PWR honk configuration was dropped before it could be sent"
                )
            }
        )
    }

    private func routePowerButtonHonkConfiguration(_ packet: Data) -> Bool {
        let label = powerButtonHonkConfigurationLabel(packet)
        return DevicePacketRouting.sendPreferredThenFallback(
            preferred: { sendNativeMapTransferPacket(packet, label: label) },
            fallback: { sendFallbackMapPacket(packet, label: label) }
        )
    }

    private func powerButtonHonkConfigurationLabel(_ packet: Data) -> String {
        let enabled = packet.count >= 3 && packet[packet.count - 3] == 1
        return "PWR honk \(enabled ? "enabled" : "disabled")"
    }

    private func schedulePowerButtonHonkRetry(
        for packet: Data,
        after delay: TimeInterval
    ) {
        powerButtonHonkRetryWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.pendingPowerButtonHonkPacket == packet else { return }
            guard PowerButtonHonkRetry.shouldRetry(
                isNavigationReady: self.isNavigationReady,
                attempt: self.powerButtonHonkAttempt
            ) else {
                self.reportPowerButtonHonkConfigurationFailure(
                    "PWR honk configuration was not acknowledged"
                )
                return
            }

            self.powerButtonHonkAttempt += 1
            if !self.transmitPowerButtonHonkConfiguration(packet) {
                self.reportPowerButtonHonkConfigurationFailure(
                    "PWR honk configuration retry could not be sent"
                )
            }
        }
        powerButtonHonkRetryWorkItem = workItem
        powerButtonHonkRetryScheduler(delay, workItem)
    }

    private func reportPowerButtonHonkConfigurationFailure(_ logMessage: String) {
        log(logMessage)
        powerButtonHonkConfigurationError =
            String(localized: "Could not apply PWR honk settings on the device.")
        clearPendingPowerButtonHonkConfiguration()
    }

    private func clearPendingPowerButtonHonkConfiguration() {
        powerButtonHonkRetryWorkItem?.cancel()
        powerButtonHonkRetryWorkItem = nil
        pendingPowerButtonHonkPacket = nil
        powerButtonHonkAttempt = 0
    }

    @discardableResult
    func requestMapTransferMode(enabled: Bool) -> Bool {
        guard !firmwareMaintenanceReconnectExpected else {
            log("Suppressed map transfer control during firmware maintenance")
            return false
        }
        var packet = Data(DeviceBLEProtocol.mapTransferControlPrefix.utf8)
        packet.append(Data((enabled ? "enter" : "exit").utf8))
        let label = enabled ? "map transfer enter" : "map transfer exit"
        return sendTransferControlPacket(
            packet,
            label: label,
            coalescingKey: "transfer.map.control"
        )
    }

    @discardableResult
    func requestMapTransferStatus() -> Bool {
        guard !firmwareMaintenanceReconnectExpected else {
            log("Suppressed map transfer status during firmware maintenance")
            return false
        }
        let packet = Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8)
        return sendTransferControlPacket(
            packet,
            label: "map transfer status",
            coalescingKey: "transfer.map.status"
        )
    }

    @discardableResult
    func requestDeviceMapLibrary(
        _ action: String = "refresh", map: DeviceInstalledMap? = nil,
        requestID: String? = nil,
        isStillValid: (() -> Bool)? = nil,
        onWriteFailure: (() -> Void)? = nil,
        onWriteSuccess: (() -> Void)? = nil
    ) -> Bool {
        guard isNavigationReady, !firmwareMaintenanceReconnectExpected,
              authenticatedWriteSession != nil,
              !mapTransferModeEnabled, deviceTransferMode.isEmpty,
              action == "refresh" || (hasFreshMapTransferStatus && deviceMapLibrary?.known == true && deviceMapLibrary?.busy == false),
              let packet = DeviceMapLibrary.command(action, map: map, requestID: requestID) else { return false }
        return sendTransferControlPacket(packet, label: "device map library \(action)",
            coalescingKey: "transfer.map.library.\(action)",
            isStillValid: isStillValid, onDrop: onWriteFailure,
            onWriteFailure: onWriteFailure, onWriteSuccess: onWriteSuccess)
    }

    func performDeviceMapLibraryCommand(
        _ action: String, map: DeviceInstalledMap,
        timeoutSeconds: TimeInterval = 600
    ) async throws {
        try Task.checkCancellation()
        guard action == "select" || action == "remove",
              pendingMapLibraryCommandID == nil else {
            throw OfflineMapPlatformError.deviceMapLibraryCommandFailed(String(localized: "Your Bicino is busy. Try again when the current map action finishes."))
        }
        let deviceID = activeDeviceID
        let epoch = transferConnectionEpoch
        let requestID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        pendingMapLibraryCommandID = requestID
        var writeFailed = false
        var writeCompleted = false
        defer { pendingMapLibraryCommandID = nil }
        guard requestDeviceMapLibrary(action, map: map, requestID: requestID,
            isStillValid: { [weak self] in
                guard let self else { return false }
                return self.pendingMapLibraryCommandID == requestID &&
                    self.activeDeviceID == deviceID && self.transferConnectionEpoch == epoch
            },
            onWriteFailure: { writeFailed = true },
            onWriteSuccess: { writeCompleted = true }) else {
            throw OfflineMapPlatformError.deviceMapLibraryCommandFailed(String(localized: "Your Bicino is busy or disconnected. Reconnect and try again."))
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        var nextStatusRequest = ProcessInfo.processInfo.systemUptime
        while true {
            try Task.checkCancellation()
            guard activeDeviceID == deviceID, transferConnectionEpoch == epoch else {
                throw OfflineMapPlatformError.deviceMapLibraryCommandFailed(String(localized: "The connection changed before the map action was confirmed. Reconnect and check the active map."))
            }
            // An ATT acknowledgement alone is not renderer/persistence proof.
            // Only this command's complete inventory can confirm its result.
            if let library = deviceMapLibrary, library.commandID == requestID {
                if let error = library.commandError, !error.isEmpty {
                    throw OfflineMapPlatformError.deviceMapLibraryCommandFailed(DeviceMapLibrary.errorDescription(error))
                }
                if library.isComplete,
                   (action == "select" ? library.selectedSessionID == map.sessionID :
                    !library.maps.contains(where: { $0.sessionID == map.sessionID })) {
                    return
                }
                // The Bicino reads a map in full after switching to it. It may
                // already have found damage and gone back to the map before.
                if action == "select", library.isComplete,
                   library.maps.contains(where: { $0.sessionID == map.sessionID && !$0.isAvailable }) {
                    throw OfflineMapPlatformError.deviceMapLibraryCommandFailed(DeviceMapLibrary.errorDescription("library_integrity"))
                }
            }
            guard !writeFailed else {
                throw OfflineMapPlatformError.deviceMapLibraryCommandFailed(String(localized: "The Bluetooth map command failed. Reconnect your Bicino and check its active map before trying again."))
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard now < deadline else {
                throw OfflineMapPlatformError.deviceMapLibraryCommandFailed(String(localized: "The map action was not confirmed. Reconnect your Bicino and check its active map."))
            }
            if writeCompleted, now >= nextStatusRequest {
                requestMapTransferStatus()
                nextStatusRequest = now + 2
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    @discardableResult
    func requestMapOperationStatus(operationID: String) -> Bool {
        guard supportsMapOperationsV1,
              !firmwareMaintenanceReconnectExpected,
              isNavigationReady,
              authenticatedWriteSession != nil,
              let packet = MapOperationQueryPacket.make(operationID: operationID) else { return false }
        let queued = sendTransferControlPacket(
            packet,
            label: "map operation status",
            coalescingKey: "transfer.map.operation.\(operationID)"
        )
        if queued { mapOperationStatus = nil }
        return queued
    }

    func resetMapTransferActivationObservation() {
        mapTransferActivationStatus = "idle"
        mapTransferActivationSequence = nil
        mapTransferActivationSessionId = ""
        mapTransferActivationMapId = ""
        mapTransferActivationStep = nil
        mapTransferActivationStepCount = nil
        mapTransferActivationProgress = nil
        mapTransferActivationError = nil
        mapTransferActivationOwnerRecoveryCode = nil
        mapTransferActivationTerminalCode = nil
    }

    @discardableResult
    func requestDeviceTransferMode(
        _ mode: DeviceTransferSession.Mode,
        remoteDebugLANCredentials: RemoteDebugLANCredentials? = nil,
        remoteDebugHotspotFallbackReason: RemoteDebugHotspotFallbackReason? = nil
    ) -> Bool {
        if mode == .debug {
            deviceTransferUsedHotspotFallback = false
            deviceTransferHotspotFallbackReason = nil
        }
        var packet = Data(DeviceBLEProtocol.deviceTransferControlPrefix.utf8)
        if (mode == .debug || mode == .diagnostics),
           let remoteDebugLANCredentials {
            packet.append(remoteDebugLANCredentials.commandPayload(for: mode))
        } else if (mode == .debug || mode == .diagnostics),
                  let remoteDebugHotspotFallbackReason {
            packet.append(Data(
                "enter|\(mode.rawValue)|h1|\(remoteDebugHotspotFallbackReason.commandCode)".utf8
            ))
        } else {
            packet.append(Data("enter|\(mode.rawValue)".utf8))
        }
        let coalescingKey = mode == .map
            ? "transfer.map.control"
            : "transfer.device.control"
        return sendTransferControlPacket(
            packet,
            label: "\(mode.rawValue) transfer enter",
            coalescingKey: coalescingKey
        )
    }

    @discardableResult
    func requestFirmwareMaintenancePreparation() -> Bool {
        var packet = Data(DeviceBLEProtocol.deviceTransferControlPrefix.utf8)
        packet.append(Data("prepare|firmware".utf8))
        return sendTransferControlPacket(
            packet,
            label: "firmware maintenance prepare",
            coalescingKey: "transfer.device.control"
        )
    }

    func beginFirmwareMaintenanceReconnect() {
        guard !firmwareMaintenanceReconnectExpected else { return }
        firmwareMaintenanceReconnectExpected = true
        for writeClass in NavigationWriteClass.allCases
            where writeClass != .transfer {
            navigationWriteQueue.removePendingWrites(ofClass: writeClass)
        }
        log("Firmware maintenance reconnect armed; ordinary sync paused")
    }

    func endFirmwareMaintenanceReconnect() {
        guard firmwareMaintenanceReconnectExpected else { return }
        firmwareMaintenanceReconnectExpected = false
        log("Firmware maintenance reconnect ended; ordinary sync resumed")

        guard isNavigationReady, !firmwareMaintenanceActive else { return }
        requestDeviceCapabilities()
        enqueueAuthMessage("GET_NAME")
        sendInitialDeviceSettingsAfterAuthentication()
        requestDeviceTransferStatus()
        requestMapTransferStatus()
    }

    @discardableResult
    func requestDeviceTransferExit() -> Bool {
        var packet = Data(DeviceBLEProtocol.deviceTransferControlPrefix.utf8)
        packet.append(Data("exit".utf8))
        return sendTransferControlPacket(
            packet,
            label: "device transfer exit",
            coalescingKey: "transfer.device.control"
        )
    }

    @discardableResult
    func requestDeviceTransferStatus(
        forMaintenanceReconnect: Bool = false
    ) -> Bool {
        let packet = Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8)
        return sendTransferControlPacket(
            packet,
            label: "device transfer status",
            coalescingKey: "transfer.device.status",
            forMaintenanceReconnect: forMaintenanceReconnect
        )
    }

    @discardableResult
    func requestDeviceTransferTLSIdentityPreparation() -> Bool {
        var packet = Data(DeviceBLEProtocol.deviceTransferControlPrefix.utf8)
        packet.append(Data("tls|prepare".utf8))
        return sendTransferControlPacket(
            packet,
            label: "device transfer TLS identity prepare",
            coalescingKey: "transfer.device.tls"
        )
    }

    @discardableResult
    func requestDeviceTransferTLSIdentityCommit(
        certificateSHA256: String
    ) -> Bool {
        guard let fingerprint = DeviceTransferSecurityPolicy
            .normalizedCertificateSHA256(certificateSHA256) else {
            return false
        }
        var packet = Data(DeviceBLEProtocol.deviceTransferControlPrefix.utf8)
        packet.append(Data("tls|commit|\(fingerprint)".utf8))
        return sendTransferControlPacket(
            packet,
            label: "device transfer TLS identity commit",
            coalescingKey: "transfer.device.tls"
        )
    }

    @discardableResult
    func requestDeviceTransferTLSIdentityCancellation() -> Bool {
        var packet = Data(DeviceBLEProtocol.deviceTransferControlPrefix.utf8)
        packet.append(Data("tls|cancel".utf8))
        return sendTransferControlPacket(
            packet,
            label: "device transfer TLS identity cancel",
            coalescingKey: "transfer.device.tls"
        )
    }

    @discardableResult
    func sendDiagnosticsCaptureBinding(
        _ captureID: UUID? = nil,
        detailed explicitDetailedMode: Bool? = nil
    ) -> Bool {
        guard let captureID = captureID ?? diagnosticsRecorder?.currentCaptureID else {
            return false
        }
        let requestedDetailed = explicitDetailedMode ??
            (diagnosticsRecorder?.isDetailedTraceEnabled == true)
        // Capture state can rotate while BLE is disconnected and capability
        // flags are cleared. Persist the recorder's requested state before any
        // connection/capability guard so reconnect never revives a stale ride
        // ID or stale detailed consent.
        let binding = RideDiagnosticsCaptureBinding(
            captureID: captureID,
            detailed: requestedDetailed
        )
        if desiredDiagnosticsCaptureBinding != binding {
            diagnosticsCaptureBindingGeneration &+= 1
        }
        desiredDiagnosticsCaptureBinding = binding
        guard supportsRideDiagnostics else { return false }
        // Production firmware supports standard correlation but deliberately
        // omits the detailed one-Hz producer. Downgrade the binding instead of
        // sending a mode that the connected profile must reject.
        let detailed = requestedDetailed && supportsDetailedRideDiagnostics
        let mode = detailed
            ? "detailed"
            : "standard"
        let packet = Data(
            "\(DeviceBLEProtocol.deviceTransferControlPrefix)capture|1|\(mode)|\(captureID.uuidString.lowercased())".utf8
        )
        let queued = sendTransferControlPacket(
            packet,
            label: "diagnostics capture binding",
            coalescingKey: "transfer.diagnostics.capture",
            onWriteFailure: { [weak self] in
                self?.scheduleDiagnosticsCaptureBindingRetry()
            }
        )
        if queued {
            diagnosticsCaptureBindingRetryPending = false
            diagnosticsCaptureBindingRetryWorkItem?.cancel()
            diagnosticsCaptureBindingRetryWorkItem = nil
        } else {
            scheduleDiagnosticsCaptureBindingRetry()
        }
        return queued
    }

    @discardableResult
    func requestDiagnosticsLiveTail(boot: UInt32, after: UInt32) -> Bool {
        guard isNavigationReady, supportsRideDiagnostics,
              diagnosticsCaptureStatus?.schemaDigest == DiagnosticsSchema.digest else { return false }
        return sendTransferControlPacket(
            Data("\(DeviceBLEProtocol.deviceTransferControlPrefix)live|2|\(boot)|\(after)".utf8),
            label: "bounded live diagnostics", coalescingKey: "transfer.diagnostics.live")
    }

    @discardableResult
    func sendDiagnosticsCapturePolicy(_ request: DiagnosticsCaptureRequest) -> Bool {
        guard isNavigationReady, supportsRideDiagnostics, request.valid,
              let remote = diagnosticsCaptureStatus, remote.valid,
              remote.schemaDigest == DiagnosticsSchema.digest,
              request.mask & ~remote.supportedMask == 0,
              diagnosticsRecorder?.currentCaptureID == request.captureID else { return false }
        // Enqueue the binding first on the same authenticated ordered transport.
        guard sendDiagnosticsCaptureBinding(request.captureID) else { return false }
        return sendTransferControlPacket(
            Data("\(DeviceBLEProtocol.deviceTransferControlPrefix)\(request.command)".utf8),
            label: "bounded diagnostics policy", coalescingKey: "transfer.diagnostics.policy")
    }

    @discardableResult
    func sendDiagnosticsIssueMarker(_ code: RideIssueCode, incidentID: UUID? = nil) -> Bool {
        guard supportsRideDiagnostics else { return false }
        let markerSequence = nextDiagnosticsMarkerSequence
        // Only the matching registry attests the v2 marker wire contract.
        // Legacy devices still get their bounded v1 marker, without claiming
        // a shared incident UUID or durable device acknowledgement.
        let marker: String
        if let incidentID, diagnosticsCaptureStatus?.schemaDigest == DiagnosticsSchema.digest {
            marker = "mark|2|\(markerSequence)|\(code.rawValue)|\(incidentID.uuidString.lowercased())"
        } else {
            marker = "mark|1|\(markerSequence)|\(code.rawValue)"
        }
        let packet = Data("\(DeviceBLEProtocol.deviceTransferControlPrefix)\(marker)".utf8)
        let captureGeneration = diagnosticsCaptureBindingGeneration
        let captureID = diagnosticsRecorder?.currentCaptureID
        let connectionGeneration = rideDeliveryConnectionGeneration
        let replaySafe = incidentID != nil &&
            diagnosticsCaptureStatus?.valid == true &&
            diagnosticsCaptureStatus?.schemaDigest == DiagnosticsSchema.digest &&
            diagnosticsCaptureStatus?.markerReplaySafe == true
        let isCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.isNavigationReady && self.supportsRideDiagnostics &&
                self.rideDeliveryConnectionGeneration == connectionGeneration &&
                self.diagnosticsCaptureBindingGeneration == captureGeneration &&
                self.diagnosticsRecorder?.currentCaptureID == captureID &&
                self.diagnosticsIssueMarkerDelivery?.sequence == markerSequence &&
                (!replaySafe || (self.diagnosticsCaptureStatus?.valid == true &&
                    self.diagnosticsCaptureStatus?.schemaDigest == DiagnosticsSchema.digest &&
                    self.diagnosticsCaptureStatus?.markerReplaySafe == true))
        }
        // Publish before queueing: a write without response can succeed
        // before the send call returns.
        let previousDelivery = diagnosticsIssueMarkerDelivery
        diagnosticsIssueMarkerDelivery = DiagnosticsIssueMarkerDelivery(
            sequence: markerSequence,
            incidentID: incidentID,
            state: .pending
        )
        guard sendDiagnosticsIssueMarkerAttempt(
            packet,
            sequence: markerSequence,
            attempt: 1,
            replaySafe: replaySafe,
            isCurrent: isCurrent
        ) else {
            diagnosticsIssueMarkerDelivery = previousDelivery
            return false
        }
        nextDiagnosticsMarkerSequence &+= 1
        return true
    }

    private func sendDiagnosticsIssueMarkerAttempt(
        _ packet: Data,
        sequence: UInt32,
        attempt: Int,
        replaySafe: Bool,
        isCurrent: @escaping () -> Bool
    ) -> Bool {
        sendTransferControlPacket(
            packet,
            label: "diagnostics issue marker",
            coalescingKey: nil,
            isStillValid: isCurrent,
            onDrop: { [weak self] in
                self?.settleDiagnosticsIssueMarker(sequence: sequence, state: .notDelivered)
            },
            onWriteFailure: { [weak self] in
                self?.retryDiagnosticsIssueMarker(
                    packet,
                    sequence: sequence,
                    failedAttempt: attempt,
                    replaySafe: replaySafe,
                    isCurrent: isCurrent
                )
            },
            onWriteSuccess: { [weak self] in
                self?.settleDiagnosticsIssueMarker(sequence: sequence, state: .sent)
            }
        )
    }

    private func retryDiagnosticsIssueMarker(
        _ packet: Data,
        sequence: UInt32,
        failedAttempt: Int,
        replaySafe: Bool,
        isCurrent: @escaping () -> Bool
    ) {
        guard replaySafe,
              failedAttempt < DiagnosticsIssueMarkerRetryPolicy.maximumAttemptCount else {
            settleDiagnosticsIssueMarker(sequence: sequence, state: .notDelivered)
            return
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + diagnosticsIssueMarkerRetryDelay
        ) { [weak self] in
            guard let self,
                  self.diagnosticsIssueMarkerDelivery?.sequence == sequence,
                  self.diagnosticsIssueMarkerDelivery?.state == .pending else { return }
            // Recheck again at dispatch, not just here: a queued retry can be
            // overtaken by a capture binding while another ATT write is busy.
            guard isCurrent(),
                  self.sendDiagnosticsIssueMarkerAttempt(
                    packet,
                    sequence: sequence,
                    attempt: failedAttempt + 1,
                    replaySafe: replaySafe,
                    isCurrent: isCurrent
                  ) else {
                self.settleDiagnosticsIssueMarker(sequence: sequence, state: .notDelivered)
                return
            }
        }
    }

    private func settleDiagnosticsIssueMarker(
        sequence: UInt32,
        state: DiagnosticsIssueMarkerDelivery.State
    ) {
        // Only the latest marker is tracked: firmware rejects a sequence
        // below one it has already accepted, so an older retry is moot.
        guard diagnosticsIssueMarkerDelivery?.sequence == sequence,
              diagnosticsIssueMarkerDelivery?.state == .pending else { return }
        diagnosticsIssueMarkerDelivery?.state = state
    }

    @discardableResult
    func endDiagnosticsCapture() -> Bool {
        guard supportsRideDiagnostics else { return false }
        diagnosticsCaptureBindingGeneration &+= 1
        let packet = Data(
            "\(DeviceBLEProtocol.deviceTransferControlPrefix)capture_end".utf8
        )
        return sendTransferControlPacket(
            packet,
            label: "diagnostics capture end",
            coalescingKey: "transfer.diagnostics.capture"
        )
    }

    private func sendDiagnosticsCaptureBindingIfNeeded() {
        guard isConnected, isNavigationReady, supportsRideDiagnostics else { return }
        if let desiredDiagnosticsCaptureBinding {
            _ = sendDiagnosticsCaptureBinding(
                desiredDiagnosticsCaptureBinding.captureID,
                detailed: desiredDiagnosticsCaptureBinding.detailed
            )
        } else {
            _ = sendDiagnosticsCaptureBinding()
        }
    }

    private func scheduleDiagnosticsCaptureBindingRetry() {
        diagnosticsCaptureBindingRetryPending = true
        diagnosticsCaptureBindingRetryWorkItem?.cancel()
        diagnosticsCaptureBindingRetryWorkItem = nil
        guard isConnected, isNavigationReady, supportsRideDiagnostics else {
            return
        }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.diagnosticsCaptureBindingRetryPending,
                  let desired = self.desiredDiagnosticsCaptureBinding else {
                return
            }
            _ = self.sendDiagnosticsCaptureBinding(
                desired.captureID,
                detailed: desired.detailed
            )
        }
        diagnosticsCaptureBindingRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.25,
            execute: workItem
        )
    }

    private func cancelCapabilityRecovery() {
        capabilityRecoveryTimer?.invalidate()
        capabilityRecoveryTimer = nil
    }

    private func scheduleCapabilityRecovery(after delay: TimeInterval) {
        cancelCapabilityRecovery()
        capabilityRecoveryTimer = Timer.scheduledOnMainActor(
            withTimeInterval: delay, repeats: false
        ) { [weak self] timer in
            guard let self, self.capabilityRecoveryTimer === timer else { return }
            guard self.isConnected, self.isNavigationReady else {
                self.cancelCapabilityRecovery()
                return
            }
            // Stay quiet during an update, but resume on this link if it survives.
            self.scheduleCapabilityRecovery(after: min(30, delay * 2))
            if !self.firmwareMaintenanceActive && !self.firmwareMaintenanceReconnectExpected {
                self.requestDeviceCapabilities(recovering: true)
            }
        }
    }

#if HOST_TESTING
    var capabilityRecoveryTimerForTesting: Timer? { capabilityRecoveryTimer }
#endif

    @discardableResult
    func requestDeviceCapabilities(recovering: Bool = false) -> Bool {
        var packet = Data(DeviceBLEProtocol.deviceCapabilitiesPrefix.utf8)
        packet.append(DeviceBLEProtocol.deviceCapabilitiesVersion)
        let epoch = transferConnectionEpoch
        let key = recovering ? "device-capability-recovery" : nil
        let stillNeeded: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.transferConnectionEpoch == epoch && self.isNavigationReady
                && self.capabilityRecoveryTimer != nil
                && !self.firmwareMaintenanceActive && !self.firmwareMaintenanceReconnectExpected
        }
        return DevicePacketRouting.sendPreferredThenFallback(
            preferred: {
                sendNativeMapTransferPacket(
                    packet, label: "device capabilities",
                    coalescingKey: key, isStillValid: recovering ? stillNeeded : nil
                )
            },
            fallback: {
                sendFallbackMapPacket(
                    packet, label: "device capabilities",
                    coalescingKey: key, isStillValid: recovering ? stillNeeded : nil
                )
            }
        )
    }

    @discardableResult
    func requestRendererDiagnosticsSnapshot() -> Bool {
        guard supportsRendererDiagnostics else {
            rendererDiagnosticsStatus = "unsupported"
            return false
        }
        let packet = Data(DeviceBLEProtocol.rendererMetricsRequestPrefix.utf8)
        let queued = sendTransferControlPacket(
            packet,
            label: "renderer diagnostics metrics",
            coalescingKey: "renderer.diagnostics.metrics"
        )
        rendererDiagnosticsStatus = queued ? "requested" : "request failed"
        return queued
    }

    @discardableResult
    func sendRendererBenchmarkSample(
        gpsPosition: Data,
        fixtureSHA256: Data,
        sampleIndex: Int,
        sampleCount: Int,
        loop: UInt32
    ) -> Bool {
        guard isConnected, isNavigationReady,
              supportsRendererDiagnostics, supportsRendererBenchmarkSample,
              deviceGPSOverrideToken != nil,
              let marker = RendererBenchmarkMarkerPacket.data(
                fixtureSHA256: fixtureSHA256,
                sampleIndex: sampleIndex, sampleCount: sampleCount, loop: loop
              ),
              let packet = RendererBenchmarkSamplePacket.data(
                gpsPosition: gpsPosition, marker: marker
              ) else { return false }
#if HOST_TESTING
        guard let endpoint = navigationWriteEndpoint,
              packet.count <= endpoint.maximumWriteLength else { return false }
        return enqueueNavigationWrite(
            packet, endpoint: endpoint, label: "renderer benchmark sample",
            writeClass: .gpsPosition,
            coalescingKey: DeviceBLEProtocol.rendererBenchmarkSampleCoalescingKey,
            prioritized: true,
            transportWrite: endpoint.write,
            transportCanSend: endpoint.canSend,
            transportExpectsWriteResponse: endpoint.expectsWriteResponse
        )
#else
        guard let peripheral = connectedPeripheral,
              let characteristic = gpsPositionCharacteristic,
              let endpoint = navigationWriteEndpoint
        else { return false }
        let route = GPSPositionWriteRouting.route(
            hasNativeWriteWithResponse: characteristic.properties.contains(.write),
            hasNativeWriteWithoutResponse:
                characteristic.properties.contains(.writeWithoutResponse),
            payloadLength: packet.count,
            protectionOverhead: authenticatedWriteSession == nil
                ? 0 : AuthenticatedBLEWriteSession.frameOverhead,
            withResponseMaximum: peripheral.maximumWriteValueLength(for: .withResponse),
            withoutResponseMaximum: peripheral.maximumWriteValueLength(for: .withoutResponse)
        )
        let writeType: CBCharacteristicWriteType
        switch route {
        case .nativeWithResponse: writeType = .withResponse
        case .nativeWithoutResponse: writeType = .withoutResponse
        case .navigationFallback:
            // RBS1 belongs to the authenticated GPS channel only.
            return false
        }
        let expectsWriteResponse = writeType == .withResponse
        // One authenticated GPS-channel payload, coalesced as a complete unit.
        // Match ordinary GPS transport selection: prefer an ATT response over
        // depending on write-without-response credits recovering after setup.
        // Retain the shared writer's authentication, ATT and application-ACK
        // ordering instead of introducing a second writer around it.
        return enqueueNavigationWrite(
            packet, endpoint: endpoint, label: "native renderer benchmark sample",
            writeClass: .gpsPosition,
            coalescingKey: DeviceBLEProtocol.rendererBenchmarkSampleCoalescingKey,
            prioritized: true,
            transportWrite: { [weak self, weak peripheral, weak characteristic] data in
                guard let self, let peripheral, let characteristic else { return }
                self.writeDeviceData(
                    data, to: characteristic, on: peripheral, type: writeType
                )
            },
            transportCanSend: { [weak self, weak peripheral] in
                if expectsWriteResponse {
                    return self?.writeWithResponseInFlight == false
                }
                return peripheral?.canSendWriteWithoutResponse ?? false
            },
            transportExpectsWriteResponse: expectsWriteResponse,
            transportCharacteristicUUIDString: characteristic.uuid.uuidString
        )
#endif
    }

    @discardableResult
    func sendRendererBenchmarkMarker(
        fixtureSHA256: Data,
        sampleIndex: Int,
        sampleCount: Int,
        loop: UInt32
    ) -> Bool {
        guard supportsRendererDiagnostics,
              let packet = RendererBenchmarkMarkerPacket.data(
                fixtureSHA256: fixtureSHA256,
                sampleIndex: sampleIndex,
                sampleCount: sampleCount,
                loop: loop
              ) else {
            return false
        }
        return DevicePacketRouting.sendPreferredThenFallback(
            preferred: {
                sendNativeMapTransferPacket(
                    packet,
                    label: "renderer benchmark marker",
                    writeClass: .settingsControl,
                    coalescingKey: "renderer.benchmark.marker"
                )
            },
            fallback: {
                sendFallbackMapPacket(
                    packet,
                    label: "renderer benchmark marker",
                    writeClass: .settingsControl,
                    coalescingKey: "renderer.benchmark.marker"
                )
            }
        )
    }

    @discardableResult
    func beginRendererBenchmarkWindow(
        profile: RendererBenchmarkProfile,
        repeatNumber: UInt16,
        runNonce: UInt64,
        fixtureSHA256: Data,
        fixtureID: String
    ) -> Bool {
        guard supportsRendererDiagnostics,
              let packet = RendererBenchmarkWindowPacket.data(
                profile: profile,
                repeatNumber: repeatNumber,
                runNonce: runNonce,
                fixtureSHA256: fixtureSHA256,
                fixtureID: fixtureID
              ) else {
            return false
        }
        return DevicePacketRouting.sendPreferredThenFallback(
            preferred: {
                sendNativeMapTransferPacket(
                    packet,
                    label: "renderer benchmark window",
                    writeClass: .settingsControl,
                    coalescingKey: "renderer.benchmark.window",
                    prioritized: true
                )
            },
            fallback: {
                sendFallbackMapPacket(
                    packet,
                    label: "renderer benchmark window",
                    writeClass: .settingsControl,
                    coalescingKey: "renderer.benchmark.window",
                    prioritized: true
                )
            }
        )
    }

    @discardableResult
    func sendDestinationCatalog(_ payload: DeviceDestinationCatalogPayload) -> Bool {
        guard supportsDestinationPicker,
              let endpoint = navigationWriteEndpoint,
              isConnected,
              isNavigationReady,
              let frames = DeviceDestinationCatalogChunker.frames(
                payload: payload,
                transferID: nextDestinationCatalogTransferID,
                maximumWriteLength: endpoint.maximumWriteLength
              ) else {
            log("Cannot send destination catalog: picker unsupported or transport unavailable")
            return false
        }

        guard enqueueDestinationFrames(
            frames,
            endpoint: endpoint,
            label: "destination catalog generation=\(payload.generation)",
            onWriteFailure: { [weak self] in
                self?.onDestinationCatalogWriteFailure?()
            }
        ) else { return false }

        nextDestinationCatalogTransferID &+= 1
        if nextDestinationCatalogTransferID == 0 {
            nextDestinationCatalogTransferID = 1
        }
        return true
    }

    @discardableResult
    func sendDestinationStatus(
        generation: UInt32,
        token: UInt16,
        status: DeviceDestinationStatusCode,
        message: String
    ) -> Bool {
        destinationStatusSequence &+= 1
        return enqueueDestinationStatus(
            generation: generation,
            token: token,
            status: status,
            message: message,
            sequence: destinationStatusSequence,
            attempt: 0
        )
    }

    @discardableResult
    private func enqueueDestinationStatus(
        generation: UInt32,
        token: UInt16,
        status: DeviceDestinationStatusCode,
        message: String,
        sequence: UInt64,
        attempt: Int
    ) -> Bool {
        // A DREQ notification itself proves that the connected firmware knows
        // DNST. Allow the reply during the brief post-authentication window
        // before the CAPS response arrives, when the device may still show its
        // retained catalog from the previous connection.
        guard let endpoint = navigationWriteEndpoint,
              isConnected,
              isNavigationReady,
              endpoint.maximumWriteLength >= 11 else { return false }
        let packet = DeviceDestinationStatusPacketBuilder.data(
            generation: generation,
            token: token,
            status: status,
            message: message,
            maximumLength: endpoint.maximumWriteLength
        )
        guard packet.count <= endpoint.maximumWriteLength else {
            log("Cannot send destination status: write limit exceeded")
            return false
        }
        return enqueueDestinationFrames(
            [packet],
            endpoint: endpoint,
            label: "destination status \(status)",
            prioritized: true,
            coalescingKey: "destination-status",
            onWriteFailure: { [weak self] in
                self?.scheduleDestinationStatusRetry(
                    generation: generation,
                    token: token,
                    status: status,
                    message: message,
                    sequence: sequence,
                    failedAttempt: attempt
                )
            }
        )
    }

    private func scheduleDestinationStatusRetry(
        generation: UInt32,
        token: UInt16,
        status: DeviceDestinationStatusCode,
        message: String,
        sequence: UInt64,
        failedAttempt: Int
    ) {
        guard DeviceDestinationStatusRetryPolicy.shouldRetry(
            afterAttempt: failedAttempt
        ) else {
            log("Destination status write failed after all retries")
            return
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + DeviceDestinationStatusRetryPolicy.retryDelay
        ) { [weak self] in
            guard let self,
                  self.destinationStatusSequence == sequence,
                  self.isConnected,
                  self.isNavigationReady else { return }
            let didRetry = self.enqueueDestinationStatus(
                generation: generation,
                token: token,
                status: status,
                message: message,
                sequence: sequence,
                attempt: failedAttempt + 1
            )
            if !didRetry {
                self.log("Destination status retry could not be queued")
            }
        }
    }

    func sendDebugNavigationPacket() {
        let packet = "\(NavigationIconID.left)|123|Debug turn left"
        guard sendNavigationData(packet) else {
            log("Debug navigation packet was not sent")
            return
        }

        log("Sent debug navigation packet")
    }

    var debugLogText: String {
        debugEvents.joined(separator: "\n")
    }
    
    /// Attempt to reconnect to last known peripheral
    func reconnectToLastDevice() {
        guard !exclusiveWatchHandoff else {
            stopPhysicalScan(reason: "Apple Watch direct ride owns BLE")
            log("Skipping reconnect while Apple Watch direct ride is active")
            return
        }
        guard isScanDriverPoweredOn else {
            log("Cannot reconnect: Bluetooth not powered on")
            return
        }
        if reconcileCancelledPendingConnectionIfDisconnected(
            reason: "reconnect requested"
        ) {
            return
        }
        guard !hasActiveBLESession else {
            log("Skipping reconnect: connection already active")
            return
        }
        if let identifier = restoredSessionAwaitingAdvertisement {
            if identifier == lastConnectedPeripheralIdentifier {
                reconcileScanning(reason: "waiting for restored session teardown advertisement")
                checkOrScheduleSystemHeldLinkIfNeeded()
                return
            }
            restoredSessionAwaitingAdvertisement = nil
        }

        guard let uuid = lastConnectedPeripheralIdentifier else {
            log("No last connected device")
            reconcileScanning(reason: "no trusted Bike Computer saved")
            return
        }

        if isApplicationActive, autoReconnect {
            // Reuse a fresh advertisement for the saved device while the app
            // is open. A cached CoreBluetooth connect can remain pending even
            // after the Bike Computer is back in range.
            reconcileScanning(reason: "foreground trusted Bike Computer reconnect")
            checkOrScheduleSystemHeldLinkIfNeeded()
            return
        }

#if HOST_TESTING
        reconcileScanning(reason: "test trusted Bike Computer reconnect")
        return
#else
        let peripherals = centralManager.retrievePeripherals(withIdentifiers: [uuid])
        
        if let peripheral = peripherals.first {
            log("Attempting to reconnect to last device: \(peripheral.name ?? "Unknown")")
            connectToPeripheral(peripheral)
        } else {
            log("Last device not found, starting scan")
            reconcileScanning(reason: "trusted Bike Computer not cached")
        }
#endif
    }
    
    // MARK: - Private Methods
    
    private func connectToPeripheral(_ peripheral: CBPeripheral) {
        linkEndCancelToken = nil
        guard !exclusiveWatchHandoff else {
            stopPhysicalScan(reason: "Apple Watch direct ride owns BLE")
            log("Skipping connection while Apple Watch direct ride is active")
            return
        }
        guard !hasActiveBLESession else {
            log("Skipping connect: connection already active")
            return
        }
        guard restoredSessionAwaitingAdvertisement != peripheral.identifier else {
            reconcileScanning(reason: "cached link cannot prove restored session teardown")
            return
        }

        guard adoptConnectionContext(peripheral) else { return }
        centralManager.connect(peripheral, options: nil)
        log("Connecting to: \(peripheral.name ?? "Unknown")")
        updateConnectionTimeout(for: peripheral)
    }

    private func updateConnectionTimeout(for peripheral: CBPeripheral) {
        connectionTimeoutTimer?.invalidate()
        connectionTimeoutTimer = nil
        let isForegroundTrustedReconnect = isApplicationActive && autoReconnect &&
            peripheral.identifier == lastConnectedPeripheralIdentifier
        guard BLEConnectionPersistence.shouldCancelTimedOutConnection(
            isPairing: pendingPairingSession != nil,
            isForegroundTrustedReconnect: isForegroundTrustedReconnect
        ) else { return }
        startConnectionTimeout(for: peripheral)
    }

    /// Fresh and restored platform links receive the same generation, queues,
    /// authentication reset and delegate ownership before accepting callbacks.
    private func adoptConnectionContext(_ peripheral: CBPeripheral?) -> Bool {
        guard reduceRideTransport(.beginConnection) == .applied else { return false }
        invalidateLease()
        restoredSessionAwaitingAdvertisement = nil
        stopPhysicalScan(reason: "connection attempt starting")
        connectedPeripheral = peripheral
        isConnected = false
        connectedDeviceID = nil
        navigationCharacteristic = nil
        authCharacteristic = nil
        routeGeometryCharacteristic = nil
        gpsPositionCharacteristic = nil
        settingsCharacteristic = nil
        workoutTelemetryCharacteristic = nil
        rideAutomationCharacteristic = nil
        screenConfigurationCharacteristic = nil
        navigationWriteEndpoint = nil
        isNavigationReady = false
        deviceGPSOverrideToken = nil
        clearTransferState()
        deviceHasSDCard = nil
        deviceMapStateKnown = false
        deviceMapFoundForCurrentLocation = nil
        supportsDeviceMapLibrary = false
        deviceMapBlockCount = 0
        pendingAuthNonce = nil
        authFlowState = .idle
        authenticatedWriteSession = nil
        ownerAuthenticationUsesProvisionalKey = false
        queuedAuthMessages.removeAll()
        authInfoFallbackTimer?.invalidate()
        authInfoFallbackTimer = nil
        authInfoAttempts = 0
        deviceOperationTimeoutTimer?.invalidate()
        deviceOperationTimeoutTimer = nil
        advanceRideDeliveryConnectionGeneration(notifyFailure: true)
        resetNavigationWriteResponseWait()
        navigationWriteQueue.removeAll()
        lastSentPhoneBatteryPercent = nil
        lastSentPhoneBatteryCharging = nil
        authRetryTimer?.invalidate()
        authRetryTimer = nil
        authTimeoutTimer?.invalidate()
        authTimeoutTimer = nil
        peripheral?.delegate = self
        isConnecting = true
        return true
    }

    private func retireRestoredConnection(_ peripheral: CBPeripheral) {
        restoredSessionAwaitingAdvertisement = peripheral.identifier
        pendingConnectionAfterDisconnect = peripheral.identifier
        _ = reduceRideTransport(.failed(generation: rideTransportStateMachine.generation,
                                        reason: .connectionFailed))
        armRideRecoveryCancellationDeadline()
        centralManager.cancelPeripheralConnection(peripheral)
    }

    private func startConnectionTimeout(for peripheral: CBPeripheral) {
        connectionTimeoutTimer?.invalidate()
        let generation = rideTransportStateMachine.generation
        connectionTimeoutTimer = Timer.scheduledOnMainActor(withTimeInterval: connectionTimeoutDuration, repeats: false) { [weak self, weak peripheral] _ in
            guard let self else { return }
            self.connectionTimeoutTimer = nil
            guard let peripheral,
                  self.isConnecting,
                  self.rideTransportStateMachine.generation == generation,
                  self.rideTransportStateMachine.phase == .connecting,
                  !self.rideTransportStateMachine.isLinkConnected,
                  self.connectedPeripheral?.identifier == peripheral.identifier else {
                return
            }

            self.beginPendingConnectionCancellationRecovery()
            self.log("BLE connection timed out")
            if self.pendingPairingSession != nil {
                self.pairingError = String(localized: "Could not connect to that Bicino.")
                self.suppressNextReconnect = true
            }
            self.centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    private func disconnectScreenClients() {
        deviceScreenConfigurationController.disconnect(
            deviceID: connectedDeviceID,
            generation: rideDeliveryConnectionGeneration
        )
        deviceScreenActivationClient.disconnect()
        screenConfigurationCharacteristic = nil
    }

    private func clearConnectionState(preservingPendingRestoration: Bool = false) {
        invalidateLease()
        if !preservingPendingRestoration {
            pendingBluetoothRestoration = nil
            pendingRestoredPeripheralIdentifiers.removeAll()
        }
        // The cancelled link's callback can no longer be delivered to it.
        watchDirectHandoffDisconnectPeripheralID = nil
        disconnectScreenClients()
        if rideTransportStateMachine.phase != .idle {
            _ = reduceRideTransport(.disconnected(
                generation: rideTransportStateMachine.generation
            ))
        }
        cancelledPendingConnectionGeneration = nil
        restoredPendingConnectionGeneration = nil
        isConnected = false
        isConnecting = false
        supportsDeviceSettings = false
        supportsAutomaticDisplayOff = false
        supportsDisplayInactivityTimeouts = false
        connectedPeripheral = nil
        connectedDeviceID = nil
        navigationCharacteristic = nil
        authCharacteristic = nil
        routeGeometryCharacteristic = nil
        gpsPositionCharacteristic = nil
        settingsCharacteristic = nil
        workoutTelemetryCharacteristic = nil
        rideAutomationCharacteristic = nil
        screenConfigurationCharacteristic = nil
        navigationWriteEndpoint = nil
        isNavigationReady = false
        deviceGPSOverrideToken = nil
        advanceRideDeliveryConnectionGeneration(notifyFailure: true)
        resetNavigationWriteResponseWait()
        pendingAuthNonce = nil
        authFlowState = .idle
        authenticatedWriteSession = nil
        ownerAuthenticationUsesProvisionalKey = false
        queuedAuthMessages.removeAll()
        authInfoFallbackTimer?.invalidate()
        authInfoFallbackTimer = nil
        authInfoAttempts = 0
        deviceOperationTimeoutTimer?.invalidate()
        deviceOperationTimeoutTimer = nil
        navigationWriteQueue.removeAll()
        lastSentPhoneBatteryPercent = nil
        lastSentPhoneBatteryCharging = nil
        navigationFlushRetryTimer?.invalidate()
        navigationFlushRetryTimer = nil
        lastNavigationQueuePendingLogAt = .distantPast
        connectionTimeoutTimer?.invalidate()
        connectionTimeoutTimer = nil
        if !isScanning {
            cancelSystemHeldLinkCheck()
        }
        authRetryTimer?.invalidate()
        authRetryTimer = nil
        authTimeoutTimer?.invalidate()
        authTimeoutTimer = nil
        // This link's disconnect callback will be ignored as non-current.
        cancelServiceChangeReconnect()
        settlePendingDeviceOperationAfterLinkLoss()
        clearTransferState()
        stopMonitoringRSSI()
    }

    /// A rename or deregistration was still waiting for its answer when the
    /// link ended.
    private func settlePendingDeviceOperationAfterLinkLoss() {
        let outcome = BLEDeviceOperationLinkLossPolicy.outcome(
            pendingRenameDeviceID: pendingRenameDeviceID,
            pendingDeregistrationDeviceID: pendingDeregistrationDeviceID
        )
        guard outcome != .none else { return }
        pendingRenameDeviceID = nil
        pendingDeregistrationDeviceID = nil
        deviceOperationDeviceID = nil
        autoReconnect = true
        switch outcome {
        case .none:
            break
        case .reportUnconfirmed:
            pairingStatusMessage = nil
            pairingError = BLEDeregistrationConfirmationPolicy.unconfirmedMessage
        case .confirmDeregistration(let deviceID):
            beginDeregistrationConfirmation(deviceID: deviceID)
        }
    }

    private func beginDeregistrationConfirmation(deviceID: String) {
        deregistrationConfirmationDeviceID = deviceID
        pairingError = nil
        pairingStatusMessage = BLEDeregistrationConfirmationPolicy.statusMessage
        deregistrationConfirmationTimer?.invalidate()
        deregistrationConfirmationTimer = Timer.scheduledOnMainActor(
            withTimeInterval: deregistrationConfirmationTimeout,
            repeats: false
        ) { [weak self] _ in
            self?.finishDeregistrationConfirmation(
                deviceID: deviceID,
                resolution: .unreachable
            )
        }
    }

    private func finishDeregistrationConfirmation(
        deviceID: String,
        resolution: BLEDeregistrationConfirmationPolicy.Resolution
    ) {
        guard deregistrationConfirmationDeviceID == deviceID else { return }
        deregistrationConfirmationDeviceID = nil
        deregistrationConfirmationTimer?.invalidate()
        deregistrationConfirmationTimer = nil
        // Report only while this Bicino's row still shows the wait. Another
        // flow that has replaced the message since keeps its own.
        guard deviceFeedbackDeviceID == deviceID,
              resolution != .unreachable ||
                pairingStatusMessage ==
                    BLEDeregistrationConfirmationPolicy.statusMessage,
              let message = BLEDeregistrationConfirmationPolicy.errorMessage(
                  for: resolution
              ) else { return }
        pairingStatusMessage = nil
        pairingError = message
    }

    private func cancelDeregistrationConfirmation() {
        deregistrationConfirmationDeviceID = nil
        deregistrationConfirmationTimer?.invalidate()
        deregistrationConfirmationTimer = nil
    }

    private func clearTransferState() {
        cancelCapabilityRecovery()
        deviceMapLibrary = nil
        deviceMapLibraryPages = DeviceMapLibraryPages()
        mapSelectionHealth = nil
        mapSelectionHealthProjection = MapSelectionHealthProjection()
        mapSelectionHealthDeviceID = nil
        mapSelectionHealthConnectionEpoch = nil
        mapOperationStatus = nil
        mapOperationObservationGeneration &+= 1
        mapOperationConnectionEpoch = transferConnectionEpoch
        mapTransferModeEnabled = false
        mapTransferBaseURL = nil
        mapTransferAccessPointSSID = nil
        mapTransferActiveMapId = ""
        mapTransferActiveSessionId = ""
        activeDeviceMap = nil
        activeMapManifestReceipt = ""
        activeMapRendererFormat = nil
        activeMapLabelProfileVersion = nil
        activeMapLabelLanguages = []
        activeMapFontAssetHealthy = false
        activeMapPoiProfileVersion = nil
        activeMapPoiIndexProfileVersion = nil
        activeMapPoiDataHealthy = false
        activeMapPoiIndexHealthy = false
        activeMapContourLayerIncluded = false
        activeMapTopographyProfileVersion = nil
        activeMapTopographySectionHealthy = false
        activeMapTopographyQualityMode = ""
        activeMapContourMinorIntervalM = nil
        activeMapContourIndexIntervalM = nil
        activeMapContourNoDataMillionths = nil
        activeMapContainsContours = false
        activeMapTopographySourcePolicyReceiptPrefix = ""
        mapTransferActivationStatus = "idle"
        mapTransferActivationSequence = nil
        mapTransferActivationSessionId = ""
        mapTransferActivationMapId = ""
        mapTransferActivationStep = nil
        mapTransferActivationStepCount = nil
        mapTransferActivationProgress = nil
        mapTransferActivationError = nil
        mapTransferActivationOwnerRecoveryCode = nil
        mapTransferActivationTerminalCode = nil
        mapTransferLastError = nil
        mapTransferStatusDescription = "unknown"
        hasFreshMapTransferStatus = false
        mapTransferBootID = nil
        mapTransferStreamTrust = nil
        mapTransferStatusChunkTransferID = nil
        mapTransferStatusChunkCount = 0
        mapTransferStatusChunks.removeAll()
        deviceTransferStatusChunkTransferID = nil
        deviceTransferStatusChunkCount = 0
        deviceTransferStatusChunks.removeAll()
        deviceTransferMode = ""
        deviceTransferBaseURL = nil
        deviceTransferAccessPointSSID = nil
        deviceTransferAccessPointPassphrase = nil
        deviceTransferNetworkTransport = nil
        deviceTransferNetworkSSID = nil
        deviceTransferUsedHotspotFallback = false
        deviceTransferHotspotFallbackReason = nil
        deviceTransferSessionToken = nil
        deviceTransferTLSCertificateSHA256 = nil
        deviceTransferTLSIdentityVersion = 0
        deviceTransferPendingTLSCertificateSHA256 = nil
        deviceTransferPendingTLSIdentityVersion = 0
        deviceTransferGeneration = 0
        deviceTransferRemoteStatusRevision = 0
        supportsSecureDeviceTransferV1 = false
        supportsSignedMapStreamV1 = false
        supportsMapOperationsV1 = false
        supportsFirmwareMaintenanceV1 = false
        deviceTransferLegacyArchivePolicy = nil
        deviceTransferLastErrorCode = nil
        deviceTransferLastErrorMessage = nil
        deviceTransferLastErrorSequence = nil
        deviceTransferStatusRevision = 0
        deviceTransferSessionReadyRevision = 0
        deviceTransferResourceSnapshot = nil
        deviceTransferWiFiStartFailure = nil
        firmwareMaintenanceActive = false
        firmwareMaintenanceStage = "normal"
        firmwareOperation = nil
        firmwareMaintenanceCorrelation = 0
        deviceStorageBackend = nil
        deviceStoragePowerCycleRequired = nil
        devicePositionSourceStatus = nil
        devicePositionSourceStatusReceivedAt = nil
        firmwareUpdateStatus = "unknown"
        firmwareOTAEligible = nil
        firmwareOTAEligibilityCode = nil
        firmwareInactivePartition = nil
        firmwareMaximumImageBytes = nil
        firmwareRunningPartition = nil
        firmwareBuildProfile = nil
        firmwareOTAState = nil
        firmwareBootSequence = nil
        firmwareBootFingerprint = nil
        firmwareBootNormalReady = false
        firmwareBootMaintenance = false
        firmwareTarget = ""
        firmwareVersion = ""
        firmwareBuild = 0
        firmwareGitSha = ""
        firmwareUpdateReceivedBytes = 0
        firmwareUpdateTotalBytes = 0
        firmwareFlashOwnerStackHighWaterBytes = nil
        firmwareUpdateLastError = nil
        supportsDeviceSounds = false
        supportsAutomaticDisplayOff = false
        supportsDisplayInactivityTimeouts = false
        supportsPowerButtonHonk = false
        supportsPowerButtonHonkAcknowledgement = false
        supportsIndependentMapProfiles = false
        supportsExtendedMapVisibility = false
        supportsBirdsEyeMapNavigation = false
        supportsBirdsEyeMapNavigationPerspective = false
        supportsBirdsEyeMapNavigationStrongerPerspective = false
        supportsBatteryStatusScreen = false
        supportsDestinationPicker = false
        supportsStreetLabels = false
        supports3DBuildings = false
        supportsMapPois = false
        supportsMapNavigationOrientation = false
        navigationBatterySaving = nil
        mapTheme = nil
        supportsTerrainExperiments = false
        supportsNavigation3DTerrain = false
        supportsFineHillshade = false
        supportsTopographicContours = false
        supportsGroupRiders = false
        supportsFriendMarkerScale = false
        supportsClockScreen = false
        supportsRouteElevation = false
        supportsRouteReferenceTrack = false
        supportsScreenActivation = false
        supportsDeviceLanguage = false
        deviceLanguageRecord = nil
        supportsRideAutomation = false
        supportsExplicitInvalidGPSHeading = false
        supportsScopedWatchController = false
        watchControllerIDHex = nil
        hasReceivedWatchControllerStatus = false
        pendingWatchControllerOperation = nil
        watchControllerOperationStatus = nil
        supportsRemoteDeviceDebug = false
        supportsGPSPositionQualityV1 = false
        supportsRendererDiagnostics = false
        supportsRendererBenchmarkSample = false
        supportsRideDiagnostics = false
        supportsDetailedRideDiagnostics = false
        diagnosticsCaptureStatus = nil
        diagnosticsLiveTail = nil
        supportsRideDeliveryAcknowledgement = false
        firmwareAdvertisesWorldRadio = false
        supportsScreenConfiguration = false
        supportsWatchGPSMotionEvidenceV1 = false
        supportsWorkoutZonesV1 = false
        workoutZoneSequence = 0
        cancelPendingRideApplicationDeliveries(notifyFailure: true)
        rendererDiagnosticsChunks.reset()
        rendererDiagnosticsSnapshotJSON = nil
        rendererDiagnosticsStatus = "unavailable"
        rendererDiagnosticsRevision = 0
        updateWorkoutTelemetryCapability(false)
        powerButtonHonkConfigurationError = nil
        nextDestinationCatalogTransferID = 1
        destinationStatusSequence &+= 1
        displayMetadata = nil
        positionSourceMetadata = nil
        capabilitiesAreProvisional = false
        hasReceivedDeviceCapabilities = false
        hasSentMapProfileForConnection = false
        hasSentMapNavigationProfileForConnection = false
        hasSentScreenSettingsForConnection = false
        hasSentAutomaticDisplayOffForConnection = false
        hasSentDisplayInactivityTimeoutsForConnection = false
        hasSentFriendMarkerScaleForConnection = false
        lastSentLocalTimeSetting = nil
        lastSentDeviceLanguage = nil
        isSendingNegotiatedMapProfiles = false
        clearPendingPowerButtonHonkConfiguration()
    }

    private func updateTrustedPeripheralDescription() {
        if let activeDeviceID,
           let active = knownDevices.first(where: { $0.deviceID == activeDeviceID }) {
            trustedPeripheralDescription = "\(active.name) (\(active.shortIdentifier))"
        } else {
            trustedPeripheralDescription = lastConnectedPeripheralIdentifier?.uuidString ?? "none"
        }
    }

    private func log(_ message: String) {
        print(message)

        let timestamp = DateFormatter.bleDebugTimestamp.string(from: Date())
        let line = "\(timestamp) \(message)"
        if Thread.isMainThread {
            appendDebugEvent(line)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.appendDebugEvent(line)
            }
        }
    }

    @discardableResult
    private func reduceRideTransport(
        _ event: RideBLETransportEventV1
    ) -> RideBLETransportTransitionV1 {
        let transition = rideTransportStateMachine.reduce(event)
        if rideTransportStateMachine.phase != .recovering {
            rideRecoveryCancellationTimer?.invalidate()
            rideRecoveryCancellationTimer = nil
            rideRecoveryMessage = nil
            cancelledPendingConnectionGeneration = nil
        }
        rideTransportPhase = rideTransportStateMachine.phase
        rideTransportFailureReason = rideTransportStateMachine.lastFailure
        diagnosticsRecorder?.record(
            level: transition == .rejectedInvalidTransition
                ? .warning
                : .info,
            category: .ble,
            event: "ride_transport_transition",
            fields: [
                "role": rideTransportStateMachine.role.rawValue,
                "phase": rideTransportStateMachine.phase.rawValue,
                "generation": String(rideTransportStateMachine.generation),
                "transition": String(describing: transition),
                "reason": rideTransportStateMachine.lastFailure?.rawValue
                    ?? "none",
            ]
        )
        return transition
    }

    private func beginPendingConnectionCancellationRecovery() {
        connectionTimeoutTimer?.invalidate()
        connectionTimeoutTimer = nil
        guard rideTransportStateMachine.phase == .connecting,
              !rideTransportStateMachine.isLinkConnected else {
            return
        }
        let generation = rideTransportStateMachine.generation
        guard reduceRideTransport(.failed(
            generation: generation,
            reason: .connectionFailed
        )) == .applied else {
            return
        }
        cancelledPendingConnectionGeneration = generation
        armRideRecoveryCancellationDeadline()
    }

    private func armRideRecoveryCancellationDeadline() {
        let generation = rideTransportStateMachine.generation
        guard reduceRideTransport(.recoveryCancellationRequested(generation: generation)) == .applied else { return }
        rideRecoveryCancellationTimer = Timer.scheduledOnMainActor(
            withTimeInterval: rideRecoveryCancellationTimeout, repeats: false
        ) { [weak self] _ in
            self?.rideRecoveryCancellationExpired(generation: generation)
        }
    }

    private func rideRecoveryCancellationExpired(generation: UInt64) {
        guard rideTransportStateMachine.generation == generation,
              rideTransportStateMachine.phase == .recovering,
              rideTransportStateMachine.recoveryPhase == .cancelling else { return }
        rideRecoveryCancellationTimer = nil
        if reconcileCancelledPendingConnectionIfDisconnected(
            reason: "recovery cancellation deadline",
            allowWhileCancelling: true
        ) {
            return
        }
        guard reduceRideTransport(.recoveryCancellationTimedOut(generation: generation)) == .applied else { return }
        rideRecoveryMessage = RideBLERecoveryPolicyV1.blockedMessage
        log("Ride recovery cancellation timed out; waiting for a real disconnect or radio boundary")
        replaceStalledRestoredCentralIfNeeded(generation: generation)
    }

    private func makeRestorableCentral() -> CBCentralManager {
        CBCentralManager(
            delegate: self,
            queue: nil,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey:
                    "BikeComputer.central.v2"
            ]
        )
    }

    // CoreBluetooth can strand a restored connect in .disconnecting indefinitely.
    // The cancellation warning alone is not evidence of disconnection. Retire
    // the entire callback source only for this never-connected generation.
    // Keep connected sessions, outstanding ATT work and handoffs fenced.
    private func replaceStalledRestoredCentralIfNeeded(generation: UInt64) {
        guard !replacedStalledCentral,
              generation == restoredPendingConnectionGeneration,
              generation == cancelledPendingConnectionGeneration,
              generation == rideTransportStateMachine.generation,
              rideTransportStateMachine.recoveryPhase == .cancellationTimedOut,
              !rideTransportStateMachine.isLinkConnected,
              pendingATTWrite == nil, authenticatedWriteSession == nil,
              pendingBluetoothRestoration == nil, pendingPairingSession == nil,
              deviceOperationDeviceID == nil, !exclusiveWatchHandoff,
              !explicitDiscoveryRequested, !suppressNextReconnect, autoReconnect,
              pendingScannedConnectionIdentifier == nil,
              let peripheral = connectedPeripheral,
              peripheral.identifier == lastConnectedPeripheralIdentifier,
              !locallyForgottenPeripheralIdentifiers.contains(peripheral.identifier),
              pendingConnectionAfterDisconnect == nil ||
                  pendingConnectionAfterDisconnect == peripheral.identifier,
              centralManager.state == .poweredOn, peripheral.state == .disconnecting,
              centralManager.retrievePeripherals(withIdentifiers: [peripheral.identifier])
                  .first?.state == .disconnecting else { return }

        replacedStalledCentral = true
        log("Replacing stalled Bluetooth manager after restored pending cancellation")
        peripheral.delegate = nil
        centralManager.delegate = nil
        pendingConnectionAfterDisconnect = nil
        clearConnectionState()
        // Release the previous restoration registration before creating its
        // successor. Only the new manager's poweredOn callback may start scans.
        centralManager = nil
        centralManager = makeRestorableCentral()
    }

    @discardableResult
    private func reconcileCancelledPendingConnectionIfDisconnected(
        reason: String,
        resumeAutomaticPolicy: Bool = true,
        allowWhileCancelling: Bool = false
    ) -> Bool {
        guard pendingBluetoothRestoration == nil,
              let peripheral = connectedPeripheral else { return false }
        let isBluetoothPoweredOn = centralManager?.state == .poweredOn
        let retrievedState = isBluetoothPoweredOn
            ? centralManager?.retrievePeripherals(
                withIdentifiers: [peripheral.identifier]
            ).first?.state
            : nil
        let recoveryPhase = rideTransportStateMachine.recoveryPhase
        let hasCancellationDeadlineElapsed = allowWhileCancelling
            ? recoveryPhase == .cancelling
            : recoveryPhase == .cancellationTimedOut
        guard BLEConnectionPersistence.confirmsDisconnectedWithoutCallback(
            isRecovering: rideTransportStateMachine.phase == .recovering,
            hasCancellationStarted:
                recoveryPhase == .cancelling ||
                recoveryPhase == .cancellationTimedOut,
            isLinkConnected: rideTransportStateMachine.isLinkConnected,
            isBluetoothPoweredOn: isBluetoothPoweredOn,
            peripheralState: peripheral.state,
            retrievedPeripheralState: retrievedState,
            hasPendingATTWrite: pendingATTWrite != nil,
            hasAuthenticatedSession: authenticatedWriteSession != nil,
            originatedFromNeverConnectedAttempt:
                cancelledPendingConnectionGeneration ==
                rideTransportStateMachine.generation,
            hasCancellationDeadlineElapsed: hasCancellationDeadlineElapsed
        ) else {
            return false
        }

        let peripheralID = peripheral.identifier
        let generation = rideTransportStateMachine.generation
        let pendingHandoff = BLEPendingHandoffPolicy.consume(
            &pendingConnectionAfterDisconnect
        )
        let shouldSuppressReconnect = suppressNextReconnect
        let hadPairingSession = pendingPairingSession != nil

        locallyForgottenPeripheralIdentifiers.remove(peripheralID)
        log("Cancelled pending BLE connection confirmed disconnected by CoreBluetooth (\(reason)); resuming recovery")
        diagnosticsRecorder?.record(
            level: .info,
            category: .ble,
            event: "transport_disconnected",
            fields: [
                "connectionState": "disconnected",
                "reason": "cancelled_pending_disconnected",
                "generation": String(generation),
            ]
        )
        clearConnectionState()

        guard resumeAutomaticPolicy else {
            if shouldSuppressReconnect {
                suppressNextReconnect = false
            }
            return true
        }

        if let nextIdentifier = pendingHandoff {
            if restoredSessionAwaitingAdvertisement == nextIdentifier {
                reconcileScanning(
                    reason: "cancelled restored connection awaits bike advertisement"
                )
                return true
            }
            connectDiscoveredPeripheral(identifier: nextIdentifier)
            return true
        }

        if resumeExplicitDiscoveryAfterTransportEnded(
            reason: "cancelled pending connection returned to explicit discovery"
        ) {
            return true
        }

        if shouldSuppressReconnect {
            suppressNextReconnect = false
            if hadPairingSession && pairingError == nil {
                pairingError = String(localized: "Could not connect to that Bicino.")
            }
            log("Suppressing reconnect after cancelled pending connection")
            return true
        }

        if hadPairingSession {
            if pairingError == nil {
                pairingError = String(localized: "Could not connect to that Bicino.")
            }
            return true
        }

        if exclusiveWatchHandoff {
            stopPhysicalScan(reason: "Apple Watch direct ride owns BLE")
            return true
        }

        if autoReconnect {
            scheduleReconnectWithBackoff()
        }
        return true
    }

    private func clearDebugEvents() {
        if Thread.isMainThread {
            debugEvents.removeAll()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.debugEvents.removeAll()
            }
        }
    }

    private func appendDebugEvent(_ line: String) {
        debugEvents.append(line)
        if debugEvents.count > 40 {
            debugEvents.removeFirst(debugEvents.count - 40)
        }
    }

    func installNavigationWriteEndpoint(_ endpoint: NavigationWriteEndpoint?) {
        navigationWriteEndpoint = endpoint
    }

#if HOST_TESTING
    private var leaseCommandForTesting: ((String) -> Void)?

    func installOwnerSessionForTesting(yielded: Bool = false, auth: @escaping (String) -> Void) {
        invalidateLease()
        leaseCommandForTesting = auth
        watchLeadsRide = yielded
        beginOwnerNegotiation()
    }

    func authenticateOwnerSessionForTesting(auth: @escaping (String) -> Void) {
        invalidateLease()
        if rideTransportStateMachine.phase != .idle {
            _ = reduceRideTransport(.disconnected(generation: rideTransportStateMachine.generation))
        }
        _ = reduceRideTransport(.beginConnection)
        let generation = rideTransportStateMachine.generation
        _ = reduceRideTransport(.linkConnected(generation: generation))
        _ = reduceRideTransport(.authenticated(generation: generation))
        leaseCommandForTesting = auth
        watchLeadsRide = restoreWatchLeadForConnectedDevice()
        isConnected = true
        beginOwnerNegotiation()
    }

    func expireWatchDirectRidePreparationForTesting() {
        guard let deviceID = watchDirectRidePreparedDeviceID,
              let preparationID = watchDirectRidePreparationID else { return }
        endWatchDirectRidePreparation(
            deviceID: deviceID,
            preparationID: preparationID,
            exactRelease: false
        )
    }

    func finishOwnerNegotiationForTesting(explicit: Bool = true) {
        receivedOwnerCapabilities(explicit ? RideBLEGeneratedProtocolV1.extendedExplicitLeaseFeature : 0)
    }

    func injectLeaseResponseForTesting(_ message: String) {
        _ = handleLeaseReply(message)
    }

    func setConnectedDeviceIDForTesting(_ deviceID: String?) {
        connectedDeviceID = deviceID
    }

    func installWorkoutTelemetryWriteEndpoint(
        _ endpoint: WorkoutTelemetryWriteEndpoint?
    ) {
        workoutTelemetryWriteEndpointForTesting = endpoint
    }

    func installNavigationWriteQueueForTesting(
        maxCount: Int,
        priorityMaxCount: Int = 6
    ) {
        navigationWriteQueue = NavigationWriteQueue(
            maxCount: maxCount,
            priorityMaxCount: priorityMaxCount
        )
    }

    @discardableResult
    func enqueueProtectedNavigationWriteForTesting(_ data: Data) -> Bool {
        guard let endpoint = navigationWriteEndpoint else { return false }
        return enqueueNavigationWrite(
            data,
            endpoint: endpoint,
            label: "test protected transfer",
            writeClass: .transfer,
            atomically: true,
            transportWrite: endpoint.write,
            transportCanSend: endpoint.canSend,
            transportExpectsWriteResponse: endpoint.expectsWriteResponse
        )
    }

    func flushPendingNavigationWritesForTesting() {
        guard let endpoint = navigationWriteEndpoint else { return }
        flushPendingNavigationWrites(endpoint: endpoint)
    }

    @discardableResult
    func enqueueRouteSnapshotForTesting(_ data: Data) -> Bool {
        guard let endpoint = navigationWriteEndpoint else { return false }
        return enqueueNavigationWrite(
            data, endpoint: endpoint, label: "test native route snapshot",
            writeClass: .route,
            coalescingKey: data.isEmpty ? nil : "route-geometry-snapshot",
            atomically: true, transportWrite: endpoint.write,
            transportCanSend: endpoint.canSend,
            transportExpectsWriteResponse: endpoint.expectsWriteResponse
        )
    }

    func installNavigationWriteStallRecoveryForTesting(
        timeout: TimeInterval,
        recovery: @escaping () -> Void
    ) {
        navigationWriteResponseTimeout = timeout
        navigationWriteStallRecoveryForTesting = recovery
        _ = reduceRideTransport(.beginConnection)
        let generation = rideTransportStateMachine.generation
        _ = reduceRideTransport(.linkConnected(generation: generation))
        _ = reduceRideTransport(.authenticated(generation: generation))
        _ = reduceRideTransport(.leaseAccepted(generation: generation, leaseGeneration: 1))
        _ = reduceRideTransport(.capabilitiesAccepted(generation: generation, schemaVersion: 1))
    }

    func installRideRecoveryDeadlineForTesting(timeout: TimeInterval) {
        rideRecoveryCancellationTimeout = timeout
    }

    func setConnectionTimeoutForTesting(_ timeout: TimeInterval) {
        connectionTimeoutDuration = timeout
    }

    func setSystemHeldLinkCheckIntervalForTesting(_ interval: TimeInterval?) {
        systemHeldLinkCheckIntervalForTesting = interval
    }

    func retireRideRecoveryForTesting() -> () -> Void {
        let generation = rideTransportStateMachine.generation
        clearConnectionState()
        return { [weak self] in self?.rideRecoveryCancellationExpired(generation: generation) }
    }

    @discardableResult
    func enqueueUnacknowledgedTransferWriteForTesting(
        _ data: Data,
        coalescingKey: String? = "test.transfer.control",
        write: @escaping (Data) -> Void
    ) -> Bool {
        guard let endpoint = navigationWriteEndpoint else { return false }
        return enqueueNavigationWrite(
            data,
            endpoint: endpoint,
            label: "test unacknowledged transfer",
            writeClass: .transfer,
            coalescingKey: coalescingKey,
            prioritized: true,
            transportWrite: write,
            transportCanSend: { true },
            transportExpectsWriteResponse: false
        )
    }

    func sendInitialDeviceSettingsAfterAuthenticationForTesting() {
        sendInitialDeviceSettingsAfterAuthentication()
    }
#endif

    func installPowerButtonHonkRetryTiming(
        ackTimeout: TimeInterval,
        failureRetryDelay: TimeInterval
    ) {
        powerButtonHonkAckTimeout = max(0, ackTimeout)
        powerButtonHonkFailureRetryDelay = max(0, failureRetryDelay)
    }

#if HOST_TESTING
    func installPowerButtonHonkRetrySchedulerForTesting(
        _ scheduler: @escaping (TimeInterval, DispatchWorkItem) -> Void
    ) {
        powerButtonHonkRetryScheduler = scheduler
    }
#endif

    private func scheduleAuthenticationRetry(for peripheral: CBPeripheral) {
        authRetryTimer?.invalidate()
        authRetryTimer = Timer.scheduledOnMainActor(withTimeInterval: 0.6, repeats: false) { [weak self, weak peripheral] _ in
            guard let self, let peripheral else { return }
            self.beginAuthenticationIfReady(for: peripheral, source: "retry")
        }
    }

    private func startAuthenticationTimeout(for peripheral: CBPeripheral) {
        authTimeoutTimer?.invalidate()
        let generation = rideTransportStateMachine.generation
        authTimeoutTimer = Timer.scheduledOnMainActor(withTimeInterval: 12.0, repeats: false) { [weak self, weak peripheral] _ in
            guard let self,
                  self.rideTransportStateMachine.generation == generation,
                  let peripheral,
                  self.connectedPeripheral?.identifier == peripheral.identifier,
                  !self.isNavigationReady else { return }
            if self.pendingPairingSession?.matches(
                peripheralIdentifier: peripheral.identifier
            ) == true {
                self.failAuthentication(
                    String(localized: "Pairing timed out. Bring the Bicino closer and try again."),
                    peripheral: peripheral
                )
            } else {
                let handshakePhase = self.rideTransportStateMachine.phase.rawValue
                self.retireLinkForRecovery(
                    peripheral: peripheral,
                    failureReason: .connectionFailed,
                    diagnosticEvent: "trusted_handshake_timeout",
                    diagnosticFields: [
                        "reason": "trusted_handshake_timeout",
                        "phase": handshakePhase,
                    ],
                    logMessage: "BLE trusted handshake timed out"
                )
            }
        }
    }

    private func startPairingConfirmationTimeout(for peripheral: CBPeripheral) {
        authTimeoutTimer?.invalidate()
        let generation = rideTransportStateMachine.generation
        authTimeoutTimer = Timer.scheduledOnMainActor(withTimeInterval: 115.0, repeats: false) { [weak self, weak peripheral] _ in
            guard let self,
                  self.rideTransportStateMachine.generation == generation,
                  let peripheral,
                  self.connectedPeripheral?.identifier == peripheral.identifier,
                  case .awaitingPairingConfirmation = self.authFlowState else { return }
            self.failAuthentication(
                String(localized: "The pairing code expired. Start again to generate a new code."),
                peripheral: peripheral
            )
        }
    }

    private func beginAuthenticationIfReady(for peripheral: CBPeripheral, source: String = "discovery") {
        guard rideTransportStateMachine.phase != .recovering else { return }
        guard navigationCharacteristic != nil else {
            log("BLE auth not ready from \(source): navigation characteristic missing")
            return
        }
        guard authCharacteristic != nil else {
            log("BLE auth not ready from \(source): auth characteristic missing")
            return
        }
        guard case .idle = authFlowState else { return }
        authFlowState = .waitingForInfo
        authInfoAttempts = 1
        enqueueAuthMessage("INFO")
        scheduleOwnershipInfoRetry(for: peripheral)
        log("Requested Bike Computer ownership information from \(source)")
    }

    private func scheduleOwnershipInfoRetry(for peripheral: CBPeripheral) {
        authInfoFallbackTimer?.invalidate()
        authInfoFallbackTimer = Timer.scheduledOnMainActor(withTimeInterval: 0.8, repeats: false) { [weak self, weak peripheral] _ in
            guard let self, let peripheral,
                  self.connectedPeripheral?.identifier == peripheral.identifier,
                  case .waitingForInfo = self.authFlowState else { return }
            if self.authInfoAttempts < 3 {
                self.authInfoAttempts += 1
                self.enqueueAuthMessage("INFO")
                self.scheduleOwnershipInfoRetry(for: peripheral)
                return
            }
            let knownDevice = self.deviceRegistry.devices.first {
                $0.peripheralIdentifier == peripheral.identifier
            }
            let observedCandidate = self.pendingPairingCandidate ??
                self.discoveredDevices.first {
                    $0.peripheralIdentifier == peripheral.identifier
                }
            if DeviceOwnershipFlowPolicy.allowsLegacyFallback(
                knownDevice: knownDevice,
                pairingCandidate: observedCandidate
            ) {
                self.beginLegacyAuthentication()
            } else {
                self.failAuthentication(
                    String(localized: "The Bicino did not return its secure identity. Reconnect and try again."),
                    peripheral: peripheral
                )
            }
        }
    }

    private func preferredWriteType(
        for characteristic: CBCharacteristic
    ) -> CBCharacteristicWriteType? {
        if characteristic.properties.contains(.write) { return .withResponse }
        if characteristic.properties.contains(.writeWithoutResponse) { return .withoutResponse }
        return nil
    }

    private func authWriteLabel(_ type: CBCharacteristicWriteType) -> String {
        type == .withResponse ? "withResponse" : "withoutResponse"
    }

    private func handleAuthResponse(_ data: Data, peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        guard rideTransportStateMachine.phase != .recovering else { return }
        let responseData: Data
        if data.count >= 2, data[0] == 0x52, data[1] == 0x32 {
            guard let authenticatedWriteSession,
                  let plaintext = authenticatedWriteSession.notificationPayload(
                    from: data,
                    channel: .auth
                  ) else {
                log("Rejected invalid protected ownership response")
                return
            }
            responseData = plaintext
        } else {
            if authenticatedWriteSession != nil {
                log("Rejected unauthenticated ownership response")
                return
            }
            responseData = data
        }
        guard let message = BLEPairingAuthenticator.authMessage(from: responseData) else {
            log("Received undecodable BLE auth response: \(data.count) bytes hex=\(data.hexPreview)")
            return
        }
        log("Received BLE auth response: \(message.prefix(16))... (\(data.count) bytes)")

        if authenticatedWriteSession != nil, handleLeaseReply(message) { return }
        if message == "LOCKED" { return }
        if message.hasPrefix("DEVICE|") {
            handleDeviceInformation(message, peripheral: peripheral)
            return
        }
        if message.hasPrefix("PAIRING|") {
            guard let session = pendingPairingSession,
                  session.matches(peripheralIdentifier: peripheral.identifier) else {
                failAuthentication(String(localized: "Received an unexpected pairing response."), peripheral: peripheral)
                return
            }
            do {
                let material = try session.material(from: message)
                if let candidate = pendingPairingCandidate,
                   let advertisedIdentitySuffix = candidate.identitySuffix,
                   String(material.deviceID.suffix(8)).uppercased() != advertisedIdentitySuffix.uppercased() {
                    failAuthentication(String(localized: "The Bicino's identity did not match its nearby code."), peripheral: peripheral)
                    return
                }
                // Commit the credential before the physical confirmation can
                // commit ownership on the Bike Computer. This makes a lost
                // PAIRED notification recoverable on the next connection.
                guard deviceRegistry.saveProvisionalOwnerKey(
                    material.ownerKey,
                    deviceID: material.deviceID
                ) else {
                    failAuthentication(String(localized: "The secure owner credential could not be saved."), peripheral: peripheral)
                    return
                }
                pendingPairingMaterial = material
                guard ownershipLifecycle.markComparisonReady(
                    for: peripheral.identifier
                ) else {
                    failAuthentication(
                        String(localized: "The secure-pairing response arrived outside the active registration."),
                        peripheral: peripheral
                    )
                    return
                }
                authFlowState = .awaitingPairingConfirmation
                startPairingConfirmationTimeout(for: peripheral)
                pairingPrompt = BikeComputerPairingPrompt(
                    peripheralIdentifier: peripheral.identifier,
                    deviceName: session.deviceName,
                    shortIdentifier: pendingPairingCandidate?.shortIdentifier ?? String(material.deviceID.suffix(4)).uppercased(),
                    comparisonCode: material.comparisonCode,
                    isReplacingExistingRegistration:
                        deviceRegistry.ownerKey(deviceID: material.deviceID) != nil
                )
                pairingStatusMessage = nil
            } catch {
                failAuthentication(String(localized: "The Bicino returned an invalid secure-pairing response."), peripheral: peripheral)
            }
            return
        }
        if message.hasPrefix("PAIRED|") {
            handlePairedResponse(message, peripheral: peripheral)
            return
        }
        if message.hasPrefix("PAIR_READY|") {
            let parts = message.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2,
                  let material = pendingPairingMaterial,
                  parts[1].lowercased() == material.deviceID else {
                failAuthentication(String(localized: "The physical pairing confirmation did not match this device."), peripheral: peripheral)
                return
            }
            guard submitPairingConfirmationAfterDevicePress(
                from: peripheral
            ) else {
                failAuthentication(
                    String(localized: "Could not finish pairing after the physical confirmation."),
                    peripheral: peripheral
                )
                return
            }
            return
        }
        if message.hasPrefix("SERVER2|") {
            handleOwnerServerProof(message, peripheral: peripheral)
            return
        }
        if message.hasPrefix("OK2|") {
            guard case .owner(let clientNonce, let serverNonce, let deviceID, _, let ownerKey) = authFlowState,
                  let serverNonce else {
                failAuthentication(String(localized: "Received an unexpected owner confirmation."), peripheral: peripheral)
                return
            }
            let parts = message.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4, parts[1] == deviceID,
                  parts[2] == clientNonce, parts[3] == serverNonce else {
                failAuthentication(String(localized: "The owner confirmation did not match this connection."), peripheral: peripheral)
                return
            }
            authenticatedWriteSession = AuthenticatedBLEWriteSession(
                ownerKey: ownerKey,
                deviceID: deviceID,
                clientNonce: clientNonce,
                serverNonce: serverNonce
            )
            completeAuthentication(for: peripheral)
            return
        }
        if message.hasPrefix("NAME_OK|") {
            handleRenameResponse(message)
            return
        }
        if message.hasPrefix("NAME_INFO|") {
            handleDeviceNameResponse(message)
            return
        }
        if message.hasPrefix("UNPAIRED2|") {
            let parts = message.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4,
                  pendingDeregistrationDeviceID == parts[1],
                  verifyRevocationReceipt(parts: parts) else {
                log("Rejected invalid deregistration receipt")
                return
            }
            completeDeregistration(
                deviceID: parts[1],
                peripheral: peripheral
            )
            return
        }
        if message.hasPrefix("WCTRL_STAGED|") {
            handleWatchControllerStaged(message)
            return
        }
        if message.hasPrefix("WCTRL_COMMITTED|") {
            handleWatchControllerCommitted(message)
            return
        }
        if message.hasPrefix("WCTRL_REVOKED|") {
            handleWatchControllerRevoked(message)
            return
        }
        if message.hasPrefix("WCTRL_STATUS|") {
            handleWatchControllerStatus(message)
            return
        }
        if message.hasPrefix("OWNED|") || message.hasPrefix("DENIED|") {
            autoReconnect = false
            failAuthentication(
                String(localized: "This Bicino belongs to another iPhone. Hold BOOT for 8 seconds to reset ownership."),
                peripheral: peripheral
            )
            return
        }
        if message.hasPrefix("ERROR|") {
            let detail = message.split(separator: "|", maxSplits: 1).last.map(String.init) ?? String(localized: "unknown error")
            if pendingWatchControllerOperation?.awaitsFirmwareResponse == true {
                failWatchControllerOperation(
                    String(localized: "Your Bicino rejected the Apple Watch change: \(detail.replacingOccurrences(of: "_", with: " ")).")
                )
                return
            }
            if pendingRenameDeviceID != nil {
                deviceOperationTimeoutTimer?.invalidate()
                deviceOperationTimeoutTimer = nil
                pendingRenameDeviceID = nil
                deviceOperationDeviceID = nil
                pairingStatusMessage = nil
                pairingError = String(localized: "Could not rename your Bicino: \(detail.replacingOccurrences(of: "_", with: " ")).")
                return
            }
            if pendingDeregistrationDeviceID != nil {
                deviceOperationTimeoutTimer?.invalidate()
                deviceOperationTimeoutTimer = nil
                pendingDeregistrationDeviceID = nil
                deviceOperationDeviceID = nil
                pairingStatusMessage = nil
                pairingError = String(localized: "Could not deregister your Bicino: \(detail.replacingOccurrences(of: "_", with: " ")).")
                autoReconnect = true
                return
            }
            if detail == "pairing_attempt_already_used" {
                failAuthentication(
                    String(localized: "Cancel and add this Bicino again to start a new secure pairing attempt."),
                    peripheral: peripheral
                )
                return
            }
            failAuthentication(
                String(localized: "Bicino pairing failed: \(detail.replacingOccurrences(of: "_", with: " "))."),
                peripheral: peripheral
            )
            return
        }
        if message.hasPrefix("SERVER|") {
            guard case .legacy(let nonce) = authFlowState,
                  BLEPairingAuthenticator.isValidServerResponse(message, nonce: nonce) else {
                failAuthentication(String(localized: "The Bicino failed authentication."), peripheral: peripheral)
                return
            }
            let proof = BLEPairingAuthenticator.clientProof(nonce: nonce)
            enqueueAuthMessage("CLIENT|\(nonce)|\(proof)")
            return
        }
        if case .legacy(let nonce) = authFlowState, message == "OK|\(nonce)" {
            completeAuthentication(for: peripheral)
            return
        }
        log("Ignoring unexpected BLE auth response: \(message.prefix(24))")
    }

    private func handleWatchControllerStaged(_ message: String) {
        guard case .staging = pendingWatchControllerOperation else { return }
        let parts = message.split(
            separator: "|",
            omittingEmptySubsequences: false
        ).map(String.init)
        guard parts.count == 3,
              case .staging(let credential) =
                pendingWatchControllerOperation,
              parts[1].lowercased() == credential.controllerIDHex,
              let challenge = Data(ownershipHex: parts[2]),
              challenge.count == 16,
              let watchConnectivityCoordinator else {
            failWatchControllerOperation(
                String(localized: "Your Bicino returned an invalid Apple Watch enrollment challenge.")
            )
            return
        }
        let request = WatchControllerRequestV1(
            operation: .proveEnrollment,
            deviceID: credential.deviceID,
            controllerID: credential.controllerID,
            credential: credential,
            challenge: challenge
        )
        pendingWatchControllerOperation = .requestingProof(
            credential,
            challenge: challenge
        )
        watchControllerOperationStatus =
            String(localized: "Confirming the credential with Apple Watch…")
        let callbackBox = WeakBLEManagerSendableBox(self)
        watchConnectivityCoordinator.sendWatchControllerRequest(request) {
            result in
            DispatchQueue.main.async {
                callbackBox.value?.receiveWatchControllerProof(
                    result,
                    requestID: request.requestID,
                    credential: credential,
                    challenge: challenge
                )
            }
        }
    }

    private func receiveWatchControllerProof(
        _ result: Result<
            WatchControllerResponseV1,
            PhoneWatchControllerTransportError
        >,
        requestID: UUID,
        credential: WatchControllerCredentialV1,
        challenge: Data
    ) {
        guard case .requestingProof(let pending, let pendingChallenge) =
                pendingWatchControllerOperation,
              pending == credential,
              pendingChallenge == challenge else {
            return
        }
        switch result {
        case .failure:
            failWatchControllerOperation(
                String(localized: "Keep the unlocked Apple Watch nearby, open its Bicino app, and try again.")
            )
        case .success(let response):
            guard response.requestID == requestID,
                  let suppliedProof = response.proof,
                  let expectedProof = try? WatchControllerCryptographyV1
                    .enrollmentProof(
                        credential: credential,
                        challenge: challenge
                    ),
                  suppliedProof == expectedProof else {
                failWatchControllerOperation(
                    String(localized: "Apple Watch returned an invalid enrollment proof.")
                )
                return
            }
            pendingWatchControllerOperation = .committing(credential)
            watchControllerOperationStatus =
                String(localized: "Saving Apple Watch access on your Bicino…")
            enqueueAuthMessage(
                "WCTRL_COMMIT|\(credential.controllerIDHex)|\(challenge.ownershipHex)|\(suppliedProof.ownershipHex)"
            )
        }
    }

    private func handleWatchControllerCommitted(_ message: String) {
        guard case .committing = pendingWatchControllerOperation else { return }
        let parts = message.split(
            separator: "|",
            omittingEmptySubsequences: false
        ).map(String.init)
        guard parts.count == 2,
              case .committing(let credential) =
                pendingWatchControllerOperation,
              parts[1].lowercased() == credential.controllerIDHex else {
            failWatchControllerOperation(
                String(localized: "Your Bicino committed a different Apple Watch credential.")
            )
            return
        }
        enrollmentTimeouts[credential.deviceID] = nil
        watchControllerIDHex = credential.controllerIDHex
        rememberWatchControllerID(
            credential.controllerID,
            deviceID: credential.deviceID
        )
        let request = WatchControllerRequestV1(
            operation: .promote,
            deviceID: credential.deviceID,
            controllerID: credential.controllerID
        )
        guard let watchConnectivityCoordinator else {
            pendingWatchControllerOperation = nil
            watchControllerOperationStatus = nil
            watchControllerOperationError =
                String(localized: "Apple Watch access is saved on your Bicino. Open the Watch app while the iPhone is nearby to finish.")
            return
        }
        pendingWatchControllerOperation = .promoting(request.requestID)
        watchControllerOperationStatus =
            String(localized: "Finishing Apple Watch enrollment…")
        let callbackBox = WeakBLEManagerSendableBox(self)
        watchConnectivityCoordinator.sendWatchControllerRequest(request) {
            result in
            DispatchQueue.main.async {
                guard let self = callbackBox.value,
                      case .promoting(let requestID) = self.pendingWatchControllerOperation,
                      requestID == request.requestID else { return }
                self.pendingWatchControllerOperation = nil
                self.watchControllerOperationStatus = nil
                switch result {
                case .success:
                    self.watchControllerOperationError = nil
                case .failure:
                    self.watchControllerOperationError =
                        String(localized: "Apple Watch access is saved on your Bicino. Open the Watch app while the iPhone is nearby to finish.")
                }
            }
        }
    }

    private func handleWatchControllerRevoked(_ message: String) {
        guard case .revoking = pendingWatchControllerOperation else { return }
        let parts = message.split(
            separator: "|",
            omittingEmptySubsequences: false
        ).map(String.init)
        guard parts.count == 2,
              case .revoking(let deviceID, let controllerID) =
                pendingWatchControllerOperation,
              parts[1].lowercased() == controllerID.ownershipHex else {
            failWatchControllerOperation(
                String(localized: "Your Bicino revoked a different Apple Watch credential.")
            )
            return
        }
        watchConnectivityCoordinator?.queueWatchControllerRevocation(
            WatchControllerRequestV1(
                operation: .revoke,
                deviceID: deviceID,
                controllerID: controllerID
            )
        )
        pendingWatchControllerOperation = nil
        watchControllerIDHex = nil
        rememberWatchControllerID(nil, deviceID: deviceID)
        watchControllerOperationStatus = nil
        watchControllerOperationError = nil
    }

    private func handleWatchControllerStatus(_ message: String) {
        guard pendingWatchControllerOperation == nil, !hasReceivedWatchControllerStatus else { return }
        let parts = message.split(
            separator: "|",
            omittingEmptySubsequences: false
        ).map(String.init)
        guard parts.count == 2 else { return }
        if parts[1] == "none" {
            hasReceivedWatchControllerStatus = true
            watchControllerIDHex = nil
            if let deviceID = connectedDeviceID {
                if enrollmentTimeouts[deviceID, default: 0] < 2 { watchControllerOperationError = nil }
                queueRememberedWatchControllerDeletion(deviceID: deviceID)
            }
            attemptAutomaticWatchControllerEnrollment()
            return
        }
        guard let controllerID = Data(ownershipHex: parts[1]),
              controllerID.count == 16,
              let deviceID = connectedDeviceID else {
            return
        }
        enrollmentTimeouts[deviceID] = nil
        hasReceivedWatchControllerStatus = true
        watchControllerIDHex = controllerID.ownershipHex
        rememberWatchControllerID(controllerID, deviceID: deviceID)
        // Idempotently repairs an app termination or unreachable Watch between
        // the firmware commit and the Watch Keychain promotion.
        attemptWatchControllerPromotion()
    }

    private func failWatchControllerOperation(_ message: String) {
        pendingWatchControllerOperation = nil
        watchControllerOperationStatus = nil
        watchControllerOperationError = message
    }

    private func handleDeviceInformation(_ message: String, peripheral: CBPeripheral) {
        // INFO retries can each produce a DEVICE reply. Only the first may
        // start an exchange. A second would replace the pending owner nonce.
        guard case .waitingForInfo = authFlowState else { return }
        queuedAuthMessages.removeAll { $0 == Data("INFO".utf8) }
        authInfoFallbackTimer?.invalidate()
        authInfoFallbackTimer = nil
        let parts = message.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard (parts.count == 5 || parts.count == 7), parts[1] == "2",
              let deviceID = Data(ownershipHex: parts[2]),
              deviceID.count == DeviceOwnershipProtocol.deviceIDLength,
              let nameData = Data(ownershipHex: parts[4]),
              let reportedName = String(data: nameData, encoding: .utf8) else {
            failAuthentication(String(localized: "The Bicino returned invalid identity information."), peripheral: peripheral)
            return
        }
        let deviceIDHex = parts[2].lowercased()
        let isClaimed = parts[3] == "1"
        let conflictingDeviceIDs = BLEIdentityObservationPolicy.conflictingDeviceIDs(
            knownDevices: knownDevices,
            peripheralIdentifier: peripheral.identifier,
            observedDeviceID: deviceIDHex
        )
        if !conflictingDeviceIDs.isEmpty {
            observedIdentityMismatchDeviceIDs.formUnion(conflictingDeviceIDs)
            log(
                "Observed Device \(String(deviceIDHex.suffix(8)).uppercased()) " +
                "on a peripheral saved with a different identity"
            )
        }
        let existingDevice = knownDevices.first(where: {
            $0.deviceID == deviceIDHex
        })
        let resolvedName = DeviceOwnershipProtocol.resolvedInfoName(
            reportedName: reportedName,
            isClaimed: isClaimed,
            existingName: existingDevice?.name,
            peripheralName: peripheral.name
        )
        connectedDeviceID = deviceIDHex
        peripheralName = resolvedName

        if parts.count == 7,
           verifyRevocationReceipt(parts: [
               "UNPAIRED2", deviceIDHex, parts[5], parts[6]
           ]) {
            // A retained receipt is signed by the superseded key. Once the
            // user has confirmed a replacement credential, recover that new
            // credential first; deleting it here would strand a device that
            // has already committed the replacement owner.
            if deviceRegistry.hasConfirmedReplacementCredential(
                deviceID: deviceIDHex
            ) {
                log("Ignoring a receipt for the superseded owner during confirmed replacement recovery")
            } else {
                guard deviceRegistry.remove(deviceID: deviceIDHex) else {
                    failAuthentication(
                        String(localized: "The Bicino was deregistered, but its secure credential could not be removed from this iPhone. Try again."),
                        peripheral: peripheral
                    )
                    return
                }
                refreshKnownDevices()
                if pendingPairingSession == nil {
                    completeDeregistration(
                        deviceID: deviceIDHex,
                        peripheral: peripheral,
                        registryAlreadyRemoved: true
                    )
                    return
                }
            }
        }

        if let session = pendingPairingSession {
            guard session.matches(peripheralIdentifier: peripheral.identifier) else {
                failAuthentication(String(localized: "The pairing response came from a different Bicino."), peripheral: peripheral)
                return
            }
            guard !isClaimed else {
                if let credential = ownerCredential(deviceID: deviceIDHex),
                   let ownerID = deviceRegistry.installationOwnerID() {
                    ownerAuthenticationUsesProvisionalKey = credential.isProvisional
                    beginOwnerAuthentication(deviceID: deviceIDHex, ownerID: ownerID, ownerKey: credential.key)
                } else {
                    autoReconnect = false
                    failAuthentication(String(localized: "This Bicino is already registered to another iPhone."), peripheral: peripheral)
                }
                return
            }
            authFlowState = .pairing
            enqueueAuthMessage(session.pairingCommand)
            pairingStatusMessage = String(localized: "Preparing secure comparison…")
            return
        }

        if isClaimed,
           let credential = ownerCredential(deviceID: deviceIDHex),
           let ownerID = deviceRegistry.installationOwnerID() {
            // INFO is plaintext discovery data. Do not mutate the trusted
            // registry until OWNER proof succeeds in completeAuthentication.
            ownerAuthenticationUsesProvisionalKey = credential.isProvisional
            beginOwnerAuthentication(deviceID: deviceIDHex, ownerID: ownerID, ownerKey: credential.key)
        } else if isClaimed {
            autoReconnect = false
            failAuthentication(
                String(localized: "This Bicino belongs to another iPhone. Hold BOOT for 8 seconds to reset ownership."),
                peripheral: peripheral
            )
        } else {
            autoReconnect = false
            let shortIdentifier = String(deviceIDHex.suffix(4)).uppercased()
            let message = conflictingDeviceIDs.isEmpty
                ? String(localized: "This Bicino is not registered yet. Add Device \(shortIdentifier) in Settings.")
                : String(localized: "Saved registration does not match this hardware. Tap “Connect a new Bicino” and choose Device \(shortIdentifier).")
            failAuthentication(message, peripheral: peripheral)
        }
    }

    private func handlePairedResponse(_ message: String, peripheral: CBPeripheral) {
        let parts = message.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let material = pendingPairingMaterial,
              let session = pendingPairingSession,
              session.matches(peripheralIdentifier: peripheral.identifier),
              parts[1].lowercased() == material.deviceID,
              let nameData = Data(ownershipHex: parts[2]),
              let name = String(data: nameData, encoding: .utf8),
              deviceRegistry.provisionalOwnerKey(deviceID: material.deviceID) == material.ownerKey,
              deviceRegistry.isProvisionalOwnerKeyConfirmed(deviceID: material.deviceID) else {
            failAuthentication(String(localized: "The provisional owner credential is unavailable."), peripheral: peripheral)
            return
        }
        // PAIRED is still pre-authentication. Keep the asserted identity and
        // name in memory until OWNER authentication proves possession of the
        // committed key; only then may this device alter the persistent
        // registry or active-device selection.
        connectedDeviceID = material.deviceID
        peripheralName = name
        pairingStatusMessage = String(localized: "Finishing secure connection…")
        startAuthenticationTimeout(for: peripheral)
        // PAIRED is not authenticated. Keep the new key provisional until the
        // following OWNER/SERVER2/PROOF/OK2 exchange proves the hardware
        // committed the same credential.
        ownerAuthenticationUsesProvisionalKey = true
        beginOwnerAuthentication(
            deviceID: material.deviceID,
            ownerID: session.ownerID,
            ownerKey: material.ownerKey
        )
    }

    private func verifyRevocationReceipt(parts: [String]) -> Bool {
        guard parts.count == 4,
              parts[0] == "UNPAIRED2",
              Data(ownershipHex: parts[2])?.count == 16,
              Data(ownershipHex: parts[3])?.count == 32,
              let ownerID = deviceRegistry.installationOwnerID(),
              let ownerKey = deviceRegistry.ownerKey(deviceID: parts[1]) else {
            return false
        }
        return DeviceOwnerAuthenticator.isValidRevocationReceipt(
            suppliedProof: parts[3],
            key: ownerKey,
            deviceID: parts[1],
            ownerID: ownerID,
            nonce: parts[2]
        )
    }

    private func completeDeregistration(
        deviceID: String,
        peripheral: CBPeripheral,
        registryAlreadyRemoved: Bool = false
    ) {
        finishDeregistrationConfirmation(
            deviceID: deviceID,
            resolution: .deregistered
        )
        if !registryAlreadyRemoved && !deviceRegistry.remove(deviceID: deviceID) {
            deviceOperationTimeoutTimer?.invalidate()
            deviceOperationTimeoutTimer = nil
            pendingDeregistrationDeviceID = nil
            deviceOperationDeviceID = nil
            pairingStatusMessage = nil
            pairingError = String(localized: "The Bicino was deregistered, but its secure credential could not be removed from this iPhone. Try removing it again.")
            autoReconnect = false
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }
        deviceOperationTimeoutTimer?.invalidate()
        deviceOperationTimeoutTimer = nil
        pendingDeregistrationDeviceID = nil
        deviceOperationDeviceID = nil
        queueRememberedWatchControllerDeletion(deviceID: deviceID)
        disconnectScreenClients()
        deviceScreenConfigurationController.clearCache(deviceID: deviceID)
        languagePreferences[deviceID] = nil
        connectedDeviceID = nil
        explicitDiscoveryRequested = false
        isExplicitDiscoveryPausedForCandidate = false
        isOpportunisticDiscoverySuppressed = true
        clearUnknownDiscoveryState()
        refreshKnownDevices()
        pairingError = nil
        pairingStatusMessage = String(localized: "Bicino deregistered.")
        if let successor = deviceRegistry.devices.first(where: {
            $0.deviceID == deviceRegistry.activeDeviceID
        }) {
            pendingConnectionAfterDisconnect = successor.peripheralIdentifier
            autoReconnect = true
        } else {
            autoReconnect = false
        }
        centralManager.cancelPeripheralConnection(peripheral)
    }

    private func beginOwnerAuthentication(deviceID: String, ownerID: Data, ownerKey: Data) {
        guard let nonce = BLEPairingAuthenticator.makeNonce() else { return }
        authenticatedWriteSession = nil
        pendingAuthNonce = nonce
        authFlowState = .owner(clientNonce: nonce, serverNonce: nil, deviceID: deviceID, ownerID: ownerID, ownerKey: ownerKey)
        enqueueAuthMessage("OWNER|\(ownerID.ownershipHex)|\(nonce)")
    }

    private func ownerCredential(deviceID: String) -> (key: Data, isProvisional: Bool)? {
        if deviceRegistry.isProvisionalOwnerKeyConfirmed(deviceID: deviceID),
           let key = deviceRegistry.provisionalOwnerKey(deviceID: deviceID) {
            return (key, true)
        }
        if let key = deviceRegistry.ownerKey(deviceID: deviceID) {
            return (key, false)
        }
        return nil
    }

    private func handleOwnerServerProof(_ message: String, peripheral: CBPeripheral) {
        guard case .owner(let clientNonce, _, let deviceID, let ownerID, let ownerKey) = authFlowState else {
            failAuthentication("Received an unexpected owner challenge.", peripheral: peripheral)
            return
        }
        let parts = message.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5,
              parts[1] == deviceID,
              parts[2] == clientNonce,
              Data(ownershipHex: parts[3])?.count == 16 else {
            failAuthentication(String(localized: "The Bicino's owner challenge was invalid."), peripheral: peripheral)
            return
        }
        let serverNonce = parts[3]
        let expected = DeviceOwnerAuthenticator.proof(
            key: ownerKey,
            message: DeviceOwnerAuthenticator.serverMessage(
                deviceID: deviceID,
                ownerID: ownerID,
                clientNonce: clientNonce,
                serverNonce: serverNonce
            )
        )
        guard DeviceOwnerAuthenticator.isValidProof(parts[4], expected: expected) else {
            failAuthentication(String(localized: "The Bicino's owner proof was invalid."), peripheral: peripheral)
            return
        }
        let clientProof = DeviceOwnerAuthenticator.proof(
            key: ownerKey,
            message: DeviceOwnerAuthenticator.clientMessage(
                deviceID: deviceID,
                ownerID: ownerID,
                clientNonce: clientNonce,
                serverNonce: serverNonce
            )
        )
        authFlowState = .owner(
            clientNonce: clientNonce,
            serverNonce: serverNonce,
            deviceID: deviceID,
            ownerID: ownerID,
            ownerKey: ownerKey
        )
        enqueueAuthMessage("PROOF|\(ownerID.ownershipHex)|\(clientNonce)|\(serverNonce)|\(clientProof)")
    }

    private func beginLegacyAuthentication() {
        guard let nonce = BLEPairingAuthenticator.makeNonce() else { return }
        pendingAuthNonce = nonce
        authFlowState = .legacy(nonce: nonce)
        enqueueAuthMessage("HELLO|\(nonce)")
        log("Ownership protocol unavailable; trying legacy authentication")
    }

    private func enqueueAuthMessage(_ message: String) {
        guard rideTransportStateMachine.phase != .recovering else { return }
#if HOST_TESTING
        if let leaseCommandForTesting {
            leaseCommandForTesting(message)
            return
        }
#endif
        guard let data = message.data(using: .utf8) else { return }
        queuedAuthMessages.append(data)
        flushAuthMessageQueue()
    }

    private func flushAuthMessageQueue() {
        guard rideTransportStateMachine.phase != .recovering else { return }
        guard !writeWithResponseInFlight,
              !queuedAuthMessages.isEmpty,
              let peripheral = connectedPeripheral,
              let authCharacteristic,
              let writeType = preferredWriteType(for: authCharacteristic) else { return }
        if writeType == .withoutResponse,
           !peripheral.canSendWriteWithoutResponse {
            return
        }
        let message = queuedAuthMessages.removeFirst()
        let data: Data
        if let authenticatedWriteSession {
            guard let frame = authenticatedWriteSession.frame(
                payload: message,
                channel: .auth
            ) else {
                failAuthentication(String(localized: "Could not protect the ownership command."), peripheral: peripheral)
                return
            }
            data = frame
        } else {
            data = message
        }
        if writeType == .withResponse {
            beginATTWriteWait(
                owner: .authentication,
                peripheralID: peripheral.identifier,
                characteristicUUID: authCharacteristic.uuid,
                label: "authentication control",
                writeClass: .other,
                byteCount: data.count,
                applicationCommandID: nil,
                failureHandler: nil
            )
        }
        issuePeripheralWrite(
            data,
            for: authCharacteristic,
            on: peripheral,
            type: writeType
        )
        log("Sent ownership command via \(authWriteLabel(writeType))")
        if writeType == .withoutResponse { flushAuthMessageQueue() }
    }

    private func authWriteCompleted(error: Error?, peripheral: CBPeripheral) {
        guard pendingATTWrite?.owner == .authentication else { return }
        finishPendingATTWrite(error: error)
        if let error {
            failAuthentication(String(localized: "Could not send secure ownership data: \(error.localizedDescription)"), peripheral: peripheral)
            return
        }
        flushAuthMessageQueue()
        flushReadyRideWritesIfPossible()
    }

    private func retireLinkForRecovery(
        peripheral: CBPeripheral,
        failureReason: RideBLETransportFailureReasonV1,
        diagnosticEvent: String,
        diagnosticFields: [String: String],
        logMessage: String,
        suppressReconnect: Bool = false,
        beforeCancel: (() -> Void)? = nil
    ) {
        if pendingConnectionAfterDisconnect != nil {
            // This link is already being replaced; a late reply, timeout, or
            // write failure from it must not mark or suppress the next connection.
            log("Ignoring link retirement on a link being replaced: \(logMessage)")
            return
        }
        guard connectedPeripheral?.identifier == peripheral.identifier,
              rideTransportStateMachine.phase != .recovering else { return }
        beforeCancel?()
        authInfoFallbackTimer?.invalidate()
        authInfoFallbackTimer = nil
        log(logMessage)
        _ = reduceRideTransport(.failed(
            generation: rideTransportStateMachine.generation,
            reason: failureReason
        ))
        diagnosticsRecorder?.record(
            level: .warning,
            category: .ble,
            event: diagnosticEvent,
            fields: diagnosticFields
        )
        suppressNextReconnect = suppressReconnect
        // AUTH is also a post-login control channel. Fence both writers before
        // callbacks can enqueue more work on the retiring ATT transaction.
        isNavigationReady = false
        navigationWriteEndpoint = nil
        leaseTimer?.invalidate()
        leaseTimer = nil
        authTimeoutTimer?.invalidate()
        authTimeoutTimer = nil
        authRetryTimer?.invalidate()
        authRetryTimer = nil
        queuedAuthMessages.removeAll()
        navigationFlushRetryTimer?.invalidate()
        navigationFlushRetryTimer = nil
        resetNavigationWriteResponseWait()
        cancelPendingRideApplicationDeliveries(notifyFailure: true)
        armRideRecoveryCancellationDeadline()
        centralManager.cancelPeripheralConnection(peripheral)
    }

    private func failAuthentication(_ message: String, peripheral: CBPeripheral) {
        retireLinkForRecovery(
            peripheral: peripheral,
            failureReason: .authenticationFailed,
            diagnosticEvent: "authentication_failed",
            diagnosticFields: ["reason": "authentication_failed"],
            logMessage: "BLE auth failed: \(message)",
            suppressReconnect: pendingPairingSession != nil
        ) {
            self.pairingError = message
            self.pairingStatusMessage = nil
            self.pairingPrompt = nil
            self.isPairingConfirmationSubmitting = false
            if self.pendingWatchControllerOperation != nil {
                self.failWatchControllerOperation(message)
            }
        }
    }

    private func handleRenameResponse(_ message: String) {
        guard let deviceID = pendingRenameDeviceID else { return }
        let parts = message.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2,
              let nameData = Data(ownershipHex: parts[1]),
              let name = String(data: nameData, encoding: .utf8),
              var device = knownDevices.first(where: { $0.deviceID == deviceID }) else { return }
        device.name = name
        deviceRegistry.upsert(device)
        deviceOperationTimeoutTimer?.invalidate()
        deviceOperationTimeoutTimer = nil
        pendingRenameDeviceID = nil
        deviceOperationDeviceID = nil
        peripheralName = name
        pairingStatusMessage = nil
        pairingError = nil
        refreshKnownDevices()
    }

    private func handleDeviceNameResponse(_ message: String) {
        let parts = message.split(
            separator: "|",
            omittingEmptySubsequences: false
        ).map(String.init)
        guard parts.count == 2,
              let nameData = Data(ownershipHex: parts[1]),
              let name = String(data: nameData, encoding: .utf8),
              DeviceOwnershipProtocol.normalizedName(name) == name,
              let deviceID = connectedDeviceID,
              var device = knownDevices.first(where: {
                  $0.deviceID == deviceID
              }) else {
            return
        }
        device.name = name
        deviceRegistry.upsert(device)
        peripheralName = name
        refreshKnownDevices()
    }

    private func completeAuthentication(for peripheral: CBPeripheral) {
        guard rideTransportStateMachine.phase == .authenticating else {
            // A recovered or retired attempt must not install a write path.
            log("Ignoring authentication completion outside the authenticating phase")
            return
        }
        guard let characteristic = navigationCharacteristic,
              let navigationWriteType = preferredWriteType(for: characteristic) else {
            log("Navigation characteristic is not writable after authentication")
            return
        }

        let transportMaximum = peripheral.maximumWriteValueLength(for: navigationWriteType)
        let payloadMaximum = max(
            0,
            transportMaximum - (authenticatedWriteSession == nil
                ? 0
                : AuthenticatedBLEWriteSession.frameOverhead)
        )
        guard payloadMaximum > 0 else {
            failAuthentication(String(localized: "The BLE connection is too small for protected device commands."), peripheral: peripheral)
            return
        }
        // Commit the lifecycle transition before any authenticated side effect
        // so a rejected transition cannot leave a half-authenticated session.
        let transportGeneration = rideTransportStateMachine.generation
        guard reduceRideTransport(.authenticated(
            generation: transportGeneration
        )) == .applied else {
            log("Ignoring authentication completion for a retired transport generation")
            return
        }
        installNavigationWriteEndpoint(NavigationWriteEndpoint(
            maximumWriteLength: payloadMaximum,
            expectsWriteResponse: navigationWriteType == .withResponse,
            canSend: { [weak self, weak peripheral] in
                guard let self, let peripheral else { return false }
                return navigationWriteType == .withResponse
                    ? !self.writeWithResponseInFlight
                    : peripheral.canSendWriteWithoutResponse
            },
            write: { [weak self, weak peripheral, weak characteristic] data in
                guard let self, let peripheral, let characteristic else { return }
                self.writeDeviceData(data, to: characteristic, on: peripheral, type: navigationWriteType)
            }
        ))

        pendingAuthNonce = nil
        authFlowState = .authenticated
        watchLeadsRide = restoreWatchLeadForConnectedDevice()
        queuedAuthMessages.removeAll()
        isPairingMode = false
        isConnected = true
        beginOwnerNegotiation()
        supportsDeviceSettings = true
        authRetryTimer?.invalidate()
        authRetryTimer = nil
        authTimeoutTimer?.invalidate()
        authTimeoutTimer = nil
        lastConnectedPeripheralIdentifier = peripheral.identifier
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: SettingsKeys.lastPeripheralIdentifier)

        if let connectedDeviceID {
            if ownerAuthenticationUsesProvisionalKey,
               !deviceRegistry.promoteProvisionalOwnerKey(
                    deviceID: connectedDeviceID,
                    allowReplacingExisting:
                        deviceRegistry
                            .isProvisionalCredentialReplacementAuthorized(
                                deviceID: connectedDeviceID
                            )
               ) {
                failAuthentication(String(localized: "The recovered owner credential could not be finalized."), peripheral: peripheral)
                return
            }
            ownerAuthenticationUsesProvisionalKey = false
            var device = knownDevices.first(where: { $0.deviceID == connectedDeviceID })
                ?? KnownBikeComputerDevice(
                    deviceID: connectedDeviceID,
                    peripheralIdentifier: peripheral.identifier,
                    name: peripheralName.isEmpty ? DeviceOwnershipProtocol.defaultDeviceName : peripheralName,
                    lastConnectedAt: Date(),
                    isLegacy: connectedDeviceID.hasPrefix("legacy:")
                )
            device.peripheralIdentifier = peripheral.identifier
            device.lastConnectedAt = Date()
            deviceRegistry.upsert(
                device,
                makeActive: pendingPairingSession != nil ||
                    deviceRegistry.activeDeviceID == nil
            )
        } else if connectedDeviceID == nil {
            let legacyID = "legacy:\(peripheral.identifier.uuidString.lowercased())"
            connectedDeviceID = legacyID
            deviceRegistry.upsert(KnownBikeComputerDevice(
                deviceID: legacyID,
                peripheralIdentifier: peripheral.identifier,
                name: peripheralName.isEmpty ? DeviceOwnershipProtocol.defaultDeviceName : peripheralName,
                lastConnectedAt: Date(),
                isLegacy: true
            ), makeActive: pendingPairingSession != nil || knownDevices.isEmpty)
        }
        let completedPairing = pendingPairingSession != nil
        explicitDiscoveryRequested = false
        isExplicitDiscoveryPausedForCandidate = false
        pairingDiscoveryOrigin = nil
        isOpportunisticDiscoverySuppressed = true
        clearUnknownDiscoveryState()
        refreshKnownDevices()
        pairingPrompt = nil
        isPairingConfirmationSubmitting = false
        pairingStatusMessage = nil
        pairingError = nil
        if let connectedDeviceID {
            // An owner credential that still authenticates means the
            // deregistration never applied; a fresh pairing means it did.
            finishDeregistrationConfirmation(
                deviceID: connectedDeviceID,
                resolution: BLEDeregistrationConfirmationPolicy.resolution(
                    completedPairing: completedPairing
                )
            )
        }
        if completedPairing {
            completedPairingGeneration &+= 1
        }
        pendingPairingSession = nil
        ownershipLifecycle.complete()
        pendingPairingMaterial = nil
        pendingPairingCandidate = nil
        autoReconnect = true
        reconcileScanning(reason: "authentication completed")
        log("BLE peripheral authenticated")
        bluetoothPairingLostDeviceID = nil
        diagnosticsRecorder?.record(
            category: .ble,
            event: "authenticated",
            fields: ["authorized": "true"]
        )
        if firmwareMaintenanceReconnectExpected {
            log("Maintenance reconnect authenticated; requesting transfer status only")
            _ = requestDeviceTransferStatus(forMaintenanceReconnect: true)
        } else {
            enqueueAuthMessage("GET_NAME")
            sendDiagnosticsCaptureBindingIfNeeded()
            sendInitialDeviceSettingsAfterAuthentication()
            requestDeviceTransferStatus()
            requestMapTransferStatus()
        }
    }

    private func sendInitialDeviceSettingsAfterAuthentication() {
        sendSetting(id: 11, value: tapToSwitchScreens ? 1 : 0)
        sendSetting(
            id: DeviceBLEProtocol.brightnessSettingID,
            value: Int32(deviceBrightnessPercent)
        )
        sendAutomaticDisplayOffSettingAfterCapabilityNegotiation()
        sendDisplayInactivityTimeoutsAfterCapabilityNegotiation()
        sendSetting(
            id: DeviceBLEProtocol.disconnectedSleepTimeoutSettingID,
            value: disconnectedSleepTimeout.settingValue
        )
    }

    @discardableResult
    private func enqueueNavigationWrite(
        _ data: Data,
        endpoint: NavigationWriteEndpoint,
        label: String,
        isStillValid: (() -> Bool)? = nil,
        writeClass: NavigationWriteClass = .other,
        coalescingKey: String? = nil,
        prioritized: Bool = false,
        atomically: Bool = false,
        transportWrite: ((Data) -> Void)? = nil,
        transportCanSend: (() -> Bool)? = nil,
        transportExpectsWriteResponse: Bool? = nil,
        transportCharacteristicUUIDString: String? = nil,
        applicationCommandID: UUID? = nil,
        onWrite: (() -> Void)? = nil,
        onDrop: (() -> Void)? = nil,
        onWriteFailure: (() -> Void)? = nil,
        onWriteSuccess: (() -> Void)? = nil
    ) -> Bool {
        if (firmwareMaintenanceActive ||
            firmwareMaintenanceReconnectExpected) &&
            writeClass != .transfer {
            log("Suppressed \(writeClass.rawValue) write during firmware maintenance")
            return false
        }
        let write = NavigationWrite(
            data: data,
            label: label,
            isStillValid: isStillValid,
            transportWrite: transportWrite,
            onWrite: onWrite,
            onDrop: onDrop,
            onWriteFailure: onWriteFailure,
            onWriteSuccess: onWriteSuccess,
            transportCanSend: transportCanSend,
            transportExpectsWriteResponse: transportExpectsWriteResponse,
            transportCharacteristicUUIDString:
                transportCharacteristicUUIDString,
            applicationCommandID: applicationCommandID,
            writeClass: writeClass,
            coalescingKey: coalescingKey
        )
        let didEnqueue: Bool
        if writeClass == .route, atomically, !prioritized,
           applicationCommandID == nil, coalescingKey != nil {
            didEnqueue = navigationWriteQueue.enqueueLatestRouteSnapshot(write)
        } else if coalescingKey != nil {
            didEnqueue = navigationWriteQueue.enqueueCoalescing(
                write,
                prioritized: prioritized
            )
        } else if prioritized {
            didEnqueue = navigationWriteQueue.enqueuePrioritizedAtomically([write])
        } else if atomically {
            didEnqueue = navigationWriteQueue.enqueueAtomically([write])
        } else {
            if navigationWriteQueue.enqueue(write) {
                log("Navigation write queue full; dropped oldest packet")
            }
            didEnqueue = true
        }
        guard didEnqueue else {
            return false
        }

        flushPendingNavigationWrites(endpoint: endpoint)
        scheduleNavigationFlushRetryIfNeeded()
        return true
    }

    @discardableResult
    private func enqueueDestinationFrames(
        _ frames: [Data],
        endpoint: NavigationWriteEndpoint,
        label: String,
        writeClass: NavigationWriteClass = .transfer,
        prioritized: Bool = false,
        coalescingKey: String? = nil,
        onWriteFailure: (() -> Void)? = nil
    ) -> Bool {
        guard !frames.isEmpty,
              frames.allSatisfy({ $0.count <= endpoint.maximumWriteLength }) else {
            return false
        }

        let peripheral = connectedPeripheral
        let characteristic = settingsCharacteristic
        let characteristicWriteType = characteristic.flatMap {
            preferredWriteType(for: $0)
        }
        let writes = frames.enumerated().map { index, frame in
            NavigationWrite(
                data: frame,
                label: "\(characteristic == nil ? "fallback" : "native") \(label) \(index + 1)/\(frames.count)",
                transportWrite: characteristicWriteType == nil ? nil : { [weak self, weak peripheral, weak characteristic] payload in
                    guard let self, let peripheral, let characteristic,
                          let characteristicWriteType else { return }
                    self.writeDeviceData(
                        payload,
                        to: characteristic,
                        on: peripheral,
                        type: characteristicWriteType
                    )
                },
                onWriteFailure: onWriteFailure,
                transportCanSend: characteristicWriteType.map { writeType in
                    { [weak self, weak peripheral] in
                        guard let self, let peripheral else { return false }
                        return writeType == .withResponse
                            ? !self.writeWithResponseInFlight
                            : peripheral.canSendWriteWithoutResponse
                    }
                },
                transportExpectsWriteResponse:
                    characteristicWriteType.map { $0 == .withResponse },
                transportCharacteristicUUIDString:
                    characteristic?.uuid.uuidString,
                writeClass: writeClass,
                coalescingKey: coalescingKey
            )
        }
        let didEnqueue: Bool
        if prioritized, writes.count == 1, coalescingKey != nil {
            didEnqueue = navigationWriteQueue.enqueueCoalescing(
                writes[0],
                prioritized: true
            )
        } else if prioritized {
            didEnqueue = navigationWriteQueue.enqueuePrioritizedAtomically(writes)
        } else {
            didEnqueue = navigationWriteQueue.enqueueAtomically(writes)
        }
        guard didEnqueue else {
            log("Destination frames not queued: insufficient write queue capacity")
            return false
        }
        flushPendingNavigationWrites(endpoint: endpoint)
        scheduleNavigationFlushRetryIfNeeded()
        log("Queued \(frames.count) \(label) frame(s)")
        return true
    }

    /// Shows a device screen now, for Siri and Shortcuts actions. Only the
    /// owner iPhone's authenticated link carries the owner-only channel.
    func activateDeviceScreen(
        _ request: DeviceScreenActivationRequest
    ) async -> DeviceScreenActivationOutcome {
        guard isConnected, isNavigationReady, authenticatedWriteSession != nil else {
            return .notConnected
        }
        guard supportsScreenActivation else { return .unsupported }
        return await deviceScreenActivationClient.activate(request) { [weak self] frame, failed in
            self?.enqueueScreenConfigurationFrames(
                [frame],
                onSent: {},
                onWriteFailure: failed
            ) ?? false
        }
    }

    @discardableResult
    private func enqueueScreenConfigurationFrames(
        _ frames: [Data],
        onSent: @escaping () -> Void,
        onWriteFailure: @escaping () -> Void
    ) -> Bool {
        guard !frames.isEmpty,
              isConnected,
              isNavigationReady,
              authenticatedWriteSession != nil,
              let endpoint = navigationWriteEndpoint,
              let peripheral = connectedPeripheral,
              let characteristic = screenConfigurationCharacteristic,
              characteristic.properties.contains(.write) else {
            return false
        }
        let maximumPlaintext = peripheral.maximumWriteValueLength(
            for: .withResponse
        ) - AuthenticatedBLEWriteSession.frameOverhead
        guard maximumPlaintext > 0,
              frames.allSatisfy({ $0.count <= maximumPlaintext }) else {
            return false
        }
        let writes = frames.enumerated().map { index, frame in
            NavigationWrite(
                data: frame,
                label: "screen configuration \(index + 1)/\(frames.count)",
                transportWrite: { [weak self, weak peripheral, weak characteristic] payload in
                    guard let self, let peripheral, let characteristic else {
                        return
                    }
                    self.writeDeviceData(
                        payload,
                        to: characteristic,
                        on: peripheral,
                        type: .withResponse
                    )
                },
                onWrite: index == frames.count - 1 ? onSent : nil,
                onWriteFailure: onWriteFailure,
                transportCanSend: { [weak self] in
                    self?.writeWithResponseInFlight == false
                },
                transportExpectsWriteResponse: true,
                transportCharacteristicUUIDString:
                    characteristic.uuid.uuidString,
                writeClass: .settingsControl
            )
        }
        guard navigationWriteQueue.enqueueAtomically(writes) else {
            log("Screen configuration frames not queued: insufficient write queue capacity")
            return false
        }
        flushPendingNavigationWrites(endpoint: endpoint)
        scheduleNavigationFlushRetryIfNeeded()
        log("Queued \(frames.count) screen configuration frame(s)")
        return true
    }

    @discardableResult
    private func sendFallbackMapPacket(
        _ data: Data,
        label: String,
        writeClass: NavigationWriteClass = .settingsControl,
        coalescingKey: String? = nil,
        isStillValid: (() -> Bool)? = nil,
        prioritized: Bool = false,
        atomically: Bool = false,
        payloadProvider: (() -> Data)? = nil,
        onWrite: (() -> Void)? = nil,
        onDrop: (() -> Void)? = nil,
        onWriteFailure: (() -> Void)? = nil,
        onWriteSuccess: (() -> Void)? = nil
    ) -> Bool {
        guard let endpoint = navigationWriteEndpoint,
              isConnected,
              isNavigationReady else {
            log("Cannot send fallback \(label): navigation endpoint not ready")
            return false
        }

        guard data.count <= endpoint.maximumWriteLength else {
            log("Fallback \(label) not queued: \(data.count)-byte packet exceeds \(endpoint.maximumWriteLength)-byte endpoint")
            return false
        }

        guard enqueueNavigationWrite(
            data,
            endpoint: endpoint,
            label: "fallback \(label)",
            isStillValid: isStillValid,
            writeClass: writeClass,
            coalescingKey: coalescingKey,
            prioritized: prioritized,
            atomically: atomically,
            transportWrite: payloadProvider.map { provider in
                { _ in endpoint.write(provider()) }
            },
            onWrite: onWrite,
            onDrop: onDrop,
            onWriteFailure: onWriteFailure,
            onWriteSuccess: onWriteSuccess
        ) else {
            log("Fallback \(label) not queued: write queue unavailable")
            return false
        }
        log("Queued fallback \(label): \(data.count) bytes")
        return true
    }

    @discardableResult
    private func sendTransferControlPacket(
        _ data: Data,
        label: String,
        coalescingKey: String?,
        isStillValid: (() -> Bool)? = nil,
        onDrop: (() -> Void)? = nil,
        forMaintenanceReconnect: Bool = false,
        onWriteFailure: (() -> Void)? = nil,
        onWriteSuccess: (() -> Void)? = nil
    ) -> Bool {
        if DeviceTransferPacketRoutingPolicy.usesNavigationFallback(
            firmwareMaintenanceActive: firmwareMaintenanceActive,
            maintenanceReconnect: forMaintenanceReconnect
        ) {
            return sendFallbackMapPacket(
                data,
                label: label,
                writeClass: .transfer,
                coalescingKey: coalescingKey,
                isStillValid: isStillValid,
                prioritized: true,
                onDrop: onDrop,
                onWriteFailure: onWriteFailure,
                onWriteSuccess: onWriteSuccess
            )
        }
        return DevicePacketRouting.sendPreferredThenFallback(
            preferred: {
                sendNativeMapTransferPacket(
                    data,
                    label: label,
                    writeClass: .transfer,
                    coalescingKey: coalescingKey,
                    isStillValid: isStillValid,
                    prioritized: true,
                    onDrop: onDrop,
                    onWriteFailure: onWriteFailure,
                    onWriteSuccess: onWriteSuccess
                )
            },
            fallback: {
                sendFallbackMapPacket(
                    data,
                    label: label,
                    writeClass: .transfer,
                    coalescingKey: coalescingKey,
                    isStillValid: isStillValid,
                    prioritized: true,
                    onDrop: onDrop,
                    onWriteFailure: onWriteFailure,
                    onWriteSuccess: onWriteSuccess
                )
            }
        )
    }

    @discardableResult
    private func sendNativeMapTransferPacket(
        _ data: Data,
        label: String,
        writeClass: NavigationWriteClass = .settingsControl,
        coalescingKey: String? = nil,
        isStillValid: (() -> Bool)? = nil,
        prioritized: Bool = false,
        onDrop: (() -> Void)? = nil,
        onWriteFailure: (() -> Void)? = nil,
        onWriteSuccess: (() -> Void)? = nil
    ) -> Bool {
        guard isConnected,
              isNavigationReady,
              let peripheral = connectedPeripheral,
              let characteristic = settingsCharacteristic,
              let endpoint = navigationWriteEndpoint,
              let writeType = preferredWriteType(for: characteristic) else {
            return false
        }

        let protectedLength = data.count + (authenticatedWriteSession == nil
            ? 0
            : AuthenticatedBLEWriteSession.frameOverhead)
        guard data.count <= endpoint.maximumWriteLength,
              protectedLength <= peripheral.maximumWriteValueLength(
                for: writeType
              ) else { return false }
        let expectsWriteResponse = writeType == .withResponse

        guard enqueueNavigationWrite(
            data,
            endpoint: endpoint,
            label: "native \(label)",
            isStillValid: isStillValid,
            writeClass: writeClass,
            coalescingKey: coalescingKey,
            prioritized: prioritized,
            transportWrite: { [weak self, weak peripheral, weak characteristic] payload in
                guard let self, let peripheral, let characteristic else { return }
                self.writeDeviceData(
                    payload,
                    to: characteristic,
                    on: peripheral,
                    type: writeType
                )
            },
            transportCanSend: { [weak self, weak peripheral] in
                guard let self, let peripheral else { return false }
                return expectsWriteResponse
                    ? !self.writeWithResponseInFlight
                    : peripheral.canSendWriteWithoutResponse
            },
            transportExpectsWriteResponse: expectsWriteResponse,
            transportCharacteristicUUIDString:
                characteristic.uuid.uuidString,
            onDrop: onDrop,
            onWriteFailure: onWriteFailure,
            onWriteSuccess: onWriteSuccess
        ) else { return false }
        log("Queued native \(label): \(data.count) bytes")
        return true
    }

    private var navigationHasUnsettledWrites: Bool {
        navigationWriteQueue.count > 0 || writeWithResponseInFlight ||
            authWriteInFlight || !queuedAuthMessages.isEmpty ||
            isWaitingForRideApplicationAcknowledgement
    }

    func waitForNavigationWritesToDrain(timeoutSeconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while navigationHasUnsettledWrites {
            if Task.isCancelled {
                return false
            }
            if let endpoint = navigationWriteEndpoint {
                flushPendingNavigationWrites(endpoint: endpoint)
            }
            if !navigationHasUnsettledWrites {
                return true
            }
            if Date() >= deadline {
                log("Navigation write queue did not drain before timeout")
                return false
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return true
    }

    private func flushPendingNavigationWrites(endpoint: NavigationWriteEndpoint) {
        guard rideTransportStateMachine.phase != .recovering else { return }
        if watchLeadsRide && (navigationWriteQueue.containsRide || !pendingRideApplicationDeliveries.isEmpty) {
            discardRideWrites()
        }
        if navigationWriteQueue.containsRide && !mayWriteRide {
            driveLease()
            // Negotiation is timed by the capability/lease watchdogs. It is
            // not CoreBluetooth backpressure.
            if !mayWriteRide && !navigationWriteQueue.containsOwnerControl {
                navigationBackpressureStartedAt = nil
                return
            }
        }
        if !queuedAuthMessages.isEmpty {
            flushAuthMessageQueue()
            if !queuedAuthMessages.isEmpty || authWriteInFlight {
                navigationBackpressureStartedAt = nil
                return
            }
        }
        if isWaitingForRideApplicationAcknowledgement {
            navigationBackpressureStartedAt = nil
            return
        }
        // Keep every ride write behind the one acknowledged ATT transaction,
        // including write-without-response traffic. This preserves one global
        // writer order across auth and ride characteristics.
        if writeWithResponseInFlight {
            navigationBackpressureStartedAt = nil
            return
        }
        var madeProgress = false
        let holdingRide = !mayWriteRide
        navigationWriteQueue.flush(canSend: { [weak self] write in
            guard let self else { return false }
            if write.requiresRideLease && !self.mayWriteRide { return false }
            if write.writeClass == .gpsPosition && self.watchLeadsRide { return false }
            if self.writeWithResponseInFlight {
                return false
            }
            return write.transportCanSend?() ?? endpoint.canSend()
        }, holdingRide: holdingRide, maxWrites: 1) { write in
            madeProgress = true
            let payload: Data
            if let prepare = write.prepareData {
                guard let prepared = prepare() else {
                    write.onDrop?()
                    return
                }
                payload = prepared
            } else {
                payload = write.data
            }
            let expectsWriteResponse = write.transportExpectsWriteResponse
                ?? endpoint.expectsWriteResponse
            if expectsWriteResponse {
                beginNavigationWriteResponseWait(for: write)
            }
            write.perform(using: endpoint.write, preparedData: payload)
            if !expectsWriteResponse { write.onWriteSuccess?() }
            log("Sent \(write.label): \(write.data.count) bytes")
        }
        updateNavigationBackpressureWatchdog(
            madeProgress: madeProgress,
            hasPendingWrites: navigationWriteQueue.count > 0
        )
        if navigationWriteQueue.count == 0 {
            navigationFlushRetryTimer?.invalidate()
            navigationFlushRetryTimer = nil
            lastNavigationQueuePendingLogAt = .distantPast
        } else if Date().timeIntervalSince(lastNavigationQueuePendingLogAt) >= 1 {
            log("Navigation write queue pending: \(navigationWriteQueue.count)")
            lastNavigationQueuePendingLogAt = Date()
        }
        if madeProgress,
           hasReceivedDeviceCapabilities,
           supportsDeviceSettings,
           (supportsAutomaticDisplayOff &&
                !hasSentAutomaticDisplayOffForConnection ||
            supportsDisplayInactivityTimeouts &&
                !hasSentDisplayInactivityTimeoutsForConnection ||
            supportsFriendMarkerScale &&
                !hasSentFriendMarkerScaleForConnection ||
            supportsClockScreen && lastSentLocalTimeSetting == nil ||
            supportsDeviceLanguage && lastSentDeviceLanguage == nil) {
            DispatchQueue.main.async { [weak self] in
                self?.sendAutomaticDisplayOffSettingAfterCapabilityNegotiation()
                self?.sendDisplayInactivityTimeoutsAfterCapabilityNegotiation()
                self?.sendFriendMarkerScaleAfterCapabilityNegotiation()
                self?.sendLocalTimeSettingIfNeeded()
                self?.sendDeviceLanguageSettingIfNeeded()
            }
        }
    }

    private func logNavigationQueueMetricsInterval() {
#if DEBUG
        let now = ProcessInfo.processInfo.systemUptime
        let intervalMs = Int(
            max(0, (now - lastNavigationQueueMetricsUptime) * 1_000).rounded()
        )
        lastNavigationQueueMetricsUptime = now
        let metrics = navigationWriteQueue.snapshotMetricsAndReset()
        log(
            "PWRMET_IOS v=\(NavigationWriteQueueMetrics.schemaVersion) " +
            "intervalMs=\(intervalMs) " +
            "queue[depth=\(metrics.currentDepth) maxDepth=\(metrics.maxDepth) " +
            "bytes=\(metrics.currentBytes) maxBytes=\(metrics.maxBytes) " +
            "oldestMs=\(metrics.oldestPendingAgeMs) retryAgeMs=\(metrics.retryAgeMs) " +
            "enqueued=\(metrics.enqueuedFrames) flushed=\(metrics.flushedFrames) " +
            "dropped=\(metrics.droppedFrames) rejected=\(metrics.rejectedFrames) " +
            "coalesced=\(metrics.coalescedFrames) cleared=\(metrics.clearedFrames) " +
            "retries=\(metrics.retrySchedules) " +
            "backpressure=\(metrics.backpressureStops) " +
            "class[gpsDrop=\(metrics.droppedFrames(for: .gpsPosition)) " +
            "gpsCoalesce=\(metrics.coalescedFrames(for: .gpsPosition)) " +
            "navDrop=\(metrics.droppedFrames(for: .navigationSnapshot)) " +
            "navCoalesce=\(metrics.coalescedFrames(for: .navigationSnapshot)) " +
            "routeDrop=\(metrics.droppedFrames(for: .route)) " +
            "settingsDrop=\(metrics.droppedFrames(for: .settingsControl)) " +
            "transferDrop=\(metrics.droppedFrames(for: .transfer)) " +
            "workoutDrop=\(metrics.droppedFrames(for: .workoutTelemetry)) " +
            "workoutCoalesce=\(metrics.coalescedFrames(for: .workoutTelemetry)) " +
            "otherDrop=\(metrics.droppedFrames(for: .other))]]"
        )
#endif
    }

    private func completeNavigationWrite(error: Error?) {
        guard pendingATTWrite?.owner == .ride else { return }
        let writeFailureHandler = navigationWriteWithResponseFailureHandler
        let writeSuccessHandler = navigationWriteWithResponseSuccessHandler
        finishPendingATTWrite(error: error)
        if error != nil {
            writeFailureHandler?()
        } else {
            writeSuccessHandler?()
        }
        flushAuthMessageQueue()
        if isNavigationReady, let endpoint = navigationWriteEndpoint {
            flushPendingNavigationWrites(endpoint: endpoint)
            scheduleNavigationFlushRetryIfNeeded()
        }
    }

    private func beginNavigationWriteResponseWait(for write: NavigationWrite) {
        let peripheralID: UUID
        if let connectedPeripheral {
            peripheralID = connectedPeripheral.identifier
        } else {
#if HOST_TESTING
            peripheralID = UUID(
                uuidString: "00000000-0000-0000-0000-000000000001"
            )!
#else
            return
#endif
        }
        navigationBackpressureStartedAt = nil
        let characteristicUUID = write.transportCharacteristicUUIDString.map {
            CBUUID(string: $0)
        } ?? characteristicUUID
        beginATTWriteWait(
            owner: .ride,
            peripheralID: peripheralID,
            characteristicUUID: characteristicUUID,
            label: write.label,
            writeClass: write.writeClass,
            byteCount: write.data.count,
            applicationCommandID: write.applicationCommandID,
            failureHandler: write.onWriteFailure,
            successHandler: write.onWriteSuccess
        )
    }

    private func beginATTWriteWait(
        owner: ATTWriteOwner,
        peripheralID: UUID,
        characteristicUUID: CBUUID,
        label: String,
        writeClass: NavigationWriteClass,
        byteCount: Int,
        applicationCommandID: UUID?,
        failureHandler: (() -> Void)?,
        successHandler: (() -> Void)? = nil
    ) {
        precondition(pendingATTWrite == nil)
        navigationWriteWithResponseFailureHandler = failureHandler
        navigationWriteWithResponseSuccessHandler = successHandler
        navigationWriteResponseGeneration &+= 1
        if navigationWriteResponseGeneration == 0 {
            navigationWriteResponseGeneration = 1
        }
        let writeID = navigationWriteResponseGeneration
        let pending = PendingATTWrite(
            writeID: writeID,
            owner: owner,
            peripheralID: peripheralID,
            connectionGeneration: rideDeliveryConnectionGeneration,
            characteristicUUID: characteristicUUID,
            label: label,
            writeClass: writeClass,
            byteCount: byteCount,
            startedAtUptime: ProcessInfo.processInfo.systemUptime,
            applicationCommandID: applicationCommandID
        )
        pendingATTWrite = pending
        let watchdogClass = Self.attWatchdogClass(
            owner: owner,
            writeClass: writeClass,
            applicationCommandID: applicationCommandID
        )
#if HOST_TESTING
        let watchdogTimeout = navigationWriteResponseTimeout
#else
        let watchdogTimeout = RideBLEATTWatchdogPolicyV1.timeoutSeconds(
            for: watchdogClass
        )
#endif
        _ = reduceRideTransport(.writerChanged(
            generation: rideTransportStateMachine.generation,
            state: .waitingForATTResponse(writeID: writeID)
        ))
        navigationWriteResponseTimeoutTimer?.invalidate()
        navigationWriteResponseTimeoutTimer = Timer.scheduledOnMainActor(
            withTimeInterval: watchdogTimeout,
            repeats: false
        ) { [weak self] _ in
            guard let self,
                  let current = self.pendingATTWrite,
                  current.writeID == pending.writeID,
                  current.peripheralID == pending.peripheralID,
                  current.connectionGeneration == pending.connectionGeneration,
                  current.characteristicUUID == pending.characteristicUUID else {
                return
            }
            switch current.owner {
            case .authentication:
                self.finishPendingATTWrite(error: nil, timedOut: true)
                if let peripheral = self.connectedPeripheral,
                   peripheral.identifier == current.peripheralID {
                    self.failAuthentication(
                        String(localized: "Secure ownership write timed out."),
                        peripheral: peripheral
                    )
                }
            case .ride:
                self.recoverFromNavigationWriteStall()
            }
        }
    }

#if DEBUG || HOST_TESTING
    func rendererBenchmarkBLETransportEvidence()
        -> RendererBenchmarkBLETransportEvidence {
        let metrics = navigationWriteQueue.cumulativeMetrics
        let uptime = ProcessInfo.processInfo.systemUptime
        let capturedAtMs = UInt64(max(0, uptime * 1_000).rounded())
        let ageMs: Int
        if let pending = pendingATTWrite {
            ageMs = Int(max(0, (uptime - pending.startedAtUptime) * 1_000).rounded())
        } else {
            ageMs = 0
        }
        return RendererBenchmarkBLETransportEvidence(
            schema: 1,
            capturedAtUptimeMs: capturedAtMs,
            queueDepth: metrics.currentDepth,
            queueMaximumDepth: metrics.maxDepth,
            oldestPendingAgeMs: metrics.oldestPendingAgeMs,
            retryAgeMs: metrics.retryAgeMs,
            enqueuedFrames: metrics.enqueuedFrames,
            flushedFrames: metrics.flushedFrames,
            droppedFrames: metrics.droppedFrames,
            rejectedFrames: metrics.rejectedFrames,
            coalescedFrames: metrics.coalescedFrames,
            retrySchedules: metrics.retrySchedules,
            backpressureStops: metrics.backpressureStops,
            gpsCoalescedFrames: metrics.coalescedFrames(for: .gpsPosition),
            routeCoalescedFrames: metrics.coalescedFrames(for: .route),
            settingsCoalescedFrames:
                metrics.coalescedFrames(for: .settingsControl),
            inFlightClass: pendingATTWrite?.writeClass.rawValue,
            inFlightAgeMs: ageMs,
            acknowledgementCompletions:
                navigationWriteAcknowledgementCompletions,
            acknowledgementErrors: navigationWriteAcknowledgementErrors,
            acknowledgementTimeouts: navigationWriteAcknowledgementTimeouts,
            lastAcknowledgementMs: lastNavigationWriteAcknowledgementMs,
            maximumAcknowledgementMs:
                maximumNavigationWriteAcknowledgementMs,
            inFlightWriteID: pendingATTWrite?.writeID,
            inFlightSubmissionStage: pendingATTWrite?.submissionStage,
            lastTimedOutWriteID: lastTimedOutWriteID,
            lastTimedOutSubmissionStage: lastTimedOutSubmissionStage,
            ignoredWriteCallbacks: ignoredATTWriteCallbacks,
            lastWriteTiming: lastATTWriteTiming,
            slowestWriteTiming: slowestATTWriteTiming
        )
    }
#endif

    private func finishPendingATTWrite(
        error: Error?,
        timedOut: Bool = false
    ) {
        guard let pending = pendingATTWrite else { return }
        let latencyMs = max(
            0,
            Int(((ProcessInfo.processInfo.systemUptime -
                pending.startedAtUptime) * 1_000).rounded())
        )
#if DEBUG || HOST_TESTING
        if pending.owner == .ride {
            let timing = RendererATTWriteTiming(
                writeID: pending.writeID,
                connectionGeneration: pending.connectionGeneration,
                writeClass: pending.writeClass.rawValue,
                preparedAtUptimeMs: UInt64(max(0, pending.startedAtUptime * 1_000)),
                apiEntryAtUptimeMs: pending.apiEntryAtUptimeMs,
                apiReturnAtUptimeMs: pending.apiReturnAtUptimeMs,
                delegateEntryAtUptimeMs: pending.delegateEntryAtUptimeMs,
                completedAtUptimeMs: UInt64(ProcessInfo.processInfo.systemUptime * 1_000),
                outcome: timedOut ? "timeout" : (error == nil ? "success" : "error")
            )
            lastATTWriteTiming = timing
            if slowestATTWriteTiming == nil ||
                timing.durationMs > (slowestATTWriteTiming?.durationMs ?? 0) {
                slowestATTWriteTiming = timing
            }
            if timedOut {
                navigationWriteAcknowledgementTimeouts &+= 1
                lastTimedOutWriteID = pending.writeID
                lastTimedOutSubmissionStage = pending.submissionStage
            } else {
                navigationWriteAcknowledgementCompletions &+= 1
                if error != nil { navigationWriteAcknowledgementErrors &+= 1 }
            }
            lastNavigationWriteAcknowledgementMs = latencyMs
            maximumNavigationWriteAcknowledgementMs = max(
                maximumNavigationWriteAcknowledgementMs, latencyMs
            )
        }
#endif
        var fields = [
                "owner": pending.owner == .authentication ? "auth" : "ride",
                "class": pending.writeClass.rawValue,
                "bytes": Self.diagnosticByteBucket(pending.byteCount),
                "latencyMs": String(latencyMs),
                "outcome": timedOut ? "timeout" :
                    (error == nil ? "success" : "error"),
                "connectionGeneration":
                    String(pending.connectionGeneration),
            ]
        if let error = error as NSError? {
            // Keep transport evidence useful without persisting arbitrary
            // error descriptions/userInfo, which may contain private values.
            fields["errorDomain"] = ["CBATTErrorDomain", "CBErrorDomain"].contains(error.domain)
                ? error.domain : "other"
            fields["errorCode"] = String(error.code)
        }
#if DEBUG || HOST_TESTING
        fields["attemptId"] = String(pending.writeID)
        fields["phase"] = pending.submissionStage.rawValue
#endif
        diagnosticsRecorder?.record(
            level: error == nil && !timedOut ? .info : .warning,
            category: .ble,
            event: timedOut ? "att_write_timeout" : "att_write_completed",
            fields: fields
        )
        navigationWriteResponseTimeoutTimer?.invalidate()
        navigationWriteResponseTimeoutTimer = nil
        pendingATTWrite = nil
        navigationWriteResponseGeneration &+= 1
        navigationWriteWithResponseFailureHandler = nil
        navigationWriteWithResponseSuccessHandler = nil
        navigationBackpressureStartedAt = nil
        if rideTransportStateMachine.acceptsWriterCallbacks {
            let writerState: RideBLEWriterStateV1
            if let commandID = pending.applicationCommandID,
               let delivery = pendingRideApplicationDeliveries[commandID],
               delivery.physicallyDispatchedMembers.count ==
                    delivery.memberCount {
                writerState = .waitingForApplicationAcknowledgement(
                    commandID: commandID
                )
            } else {
                writerState = .idle
            }
            _ = reduceRideTransport(.writerChanged(
                generation: rideTransportStateMachine.generation,
                state: writerState
            ))
        }
    }

    private func resetNavigationWriteResponseWait() {
        navigationWriteResponseTimeoutTimer?.invalidate()
        navigationWriteResponseTimeoutTimer = nil
        pendingATTWrite = nil
        navigationWriteResponseGeneration &+= 1
        navigationWriteWithResponseFailureHandler = nil
        navigationWriteWithResponseSuccessHandler = nil
        navigationBackpressureStartedAt = nil
        // Adoption clears the previous writer after entering .connecting.
        // Only publish writer changes in phases that admit them.
        if rideTransportStateMachine.acceptsWriterCallbacks {
            _ = reduceRideTransport(.writerChanged(
                generation: rideTransportStateMachine.generation,
                state: .idle
            ))
        }
    }

    private func updateNavigationBackpressureWatchdog(
        madeProgress: Bool,
        hasPendingWrites: Bool
    ) {
        if madeProgress || !hasPendingWrites || writeWithResponseInFlight {
            navigationBackpressureStartedAt = nil
            return
        }

        let now = Date()
        guard let startedAt = navigationBackpressureStartedAt else {
            navigationBackpressureStartedAt = now
            _ = reduceRideTransport(.writerChanged(
                generation: rideTransportStateMachine.generation,
                state: .waitingForWithoutResponseReadiness
            ))
            return
        }
        guard now.timeIntervalSince(startedAt) >=
                navigationWriteResponseTimeout else {
            return
        }
        recoverFromNavigationBackpressure()
    }

    private func recoverFromNavigationBackpressure() {
        guard isNavigationReady else { return }
        _ = reduceRideTransport(.failed(
            generation: rideTransportStateMachine.generation,
            reason: .writeBackpressure
        ))
        log("BLE write-without-response backpressure timed out; reconnecting")
        navigationBackpressureStartedAt = nil
        navigationFlushRetryTimer?.invalidate()
        navigationFlushRetryTimer = nil
        isNavigationReady = false
        cancelPendingRideApplicationDeliveries(notifyFailure: true)

        armRideRecoveryCancellationDeadline()
        if let navigationWriteStallRecoveryForTesting {
            navigationWriteStallRecoveryForTesting()
            return
        }
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    private func recoverFromNavigationWriteStall() {
        guard let pending = pendingATTWrite,
              pending.owner == .ride else { return }
        _ = reduceRideTransport(.failed(
            generation: rideTransportStateMachine.generation,
            reason: .attTimeout
        ))
        let failureHandler = navigationWriteWithResponseFailureHandler
        log("Acknowledged BLE write timed out: \(pending.label); reconnecting")
        finishPendingATTWrite(error: nil, timedOut: true)
        navigationFlushRetryTimer?.invalidate()
        navigationFlushRetryTimer = nil
        isNavigationReady = false
        failureHandler?()
        cancelPendingRideApplicationDeliveries(notifyFailure: true)

        armRideRecoveryCancellationDeadline()
        if let navigationWriteStallRecoveryForTesting {
            navigationWriteStallRecoveryForTesting()
            return
        }
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

#if HOST_TESTING
#if BLUETOOTH_RESTORATION_ADAPTER_TESTING
    // Synthetic transport boundary. No keychain, proof or radio in the host double.
    func installAdapterLinkForTesting(_ peripheral: CBPeripheral, ready: Bool = true) -> CBCharacteristic {
        precondition(adoptConnectionContext(peripheral))
        centralManager(centralManager, didConnect: peripheral)
        let auth = CBCharacteristic(authCharacteristicUUID.uuidString)
        navigationCharacteristic = CBCharacteristic(characteristicUUID.uuidString)
        routeGeometryCharacteristic = CBCharacteristic(routeGeometryCharacteristicUUID.uuidString)
        authCharacteristic = auth
        if ready {
            authTimeoutTimer?.invalidate()
            connectedDeviceID = "00112233445566778899aabbccddeeff"
            let generation = rideTransportStateMachine.generation
            _ = reduceRideTransport(.authenticated(generation: generation))
            _ = reduceRideTransport(.leaseAccepted(generation: generation, leaseGeneration: 1))
            _ = reduceRideTransport(.capabilitiesAccepted(generation: generation, schemaVersion: 1))
            authFlowState = .authenticated
            isConnected = true
            isNavigationReady = true
            installNavigationWriteEndpoint(.init(maximumWriteLength: 185, expectsWriteResponse: true,
                                                 canSend: { true }, write: { _ in }))
        }
        return auth
    }

    var watchControllerIDsKeyForTesting: String { SettingsKeys.watchControllerIDsByDevice }
    func beginWatchMutationForTesting(commit: Bool) -> Timer {
        let credential = try! WatchControllerCredentialV1(
            deviceID: connectedDeviceID!, controllerID: Data(repeating: 1, count: 16),
            key: Data(repeating: 2, count: 32))
        pendingWatchControllerOperation = commit ? .committing(credential) : .staging(credential)
        enqueueAuthMessage(commit ? "WCTRL_COMMIT" : "WCTRL_STAGE")
        return watchControllerDeadline!
    }
    var watchMutationPendingForTesting: Bool { pendingWatchControllerOperation != nil }
    var autoReconnectEnabledForTesting: Bool { autoReconnect }
    func fireWatchControllerDeadlineForTesting() { watchControllerDeadline?.fire() }
    func fireAuthenticationTimeoutForTesting() { authTimeoutTimer?.fire() }
    func requestNameForTesting() { enqueueAuthMessage("GET_NAME") }
    func finishAuthenticationForTesting(_ peripheral: CBPeripheral) { completeAuthentication(for: peripheral) }
#endif
    func configureDeviceLanguageForTesting() {
        hasReceivedDeviceCapabilities = true
        supportsDeviceLanguage = true
        deviceLanguageRecord = .init(availableLanguages: 0x7f, activeLanguage: .en, letterSet: .centralEuropean)
    }
    func configureNavigationClearForTesting(_ endpoint: NavigationWriteEndpoint) {
        lastConnectedPeripheralIdentifier = nil
        navigationClearEndpointForTesting = endpoint
        installNavigationWriteEndpoint(endpoint)
        hasReceivedDeviceCapabilities = true
        supportsRideDeliveryAcknowledgement = true
        configureDeviceLanguageForTesting()
        isConnected = true
        isNavigationReady = true
    }
    var pendingNavigationClearForTesting: Bool { pendingNavigationClear != nil }
    func setRideApplicationAcknowledgementTimeoutForTesting(_ timeout: TimeInterval) {
        rideApplicationAcknowledgementTimeout = timeout
    }
    func setDiagnosticsIssueMarkerRetryDelayForTesting(_ delay: TimeInterval) {
        diagnosticsIssueMarkerRetryDelay = delay
    }
    func setSettingWriteRetryDelayForTesting(_ delay: TimeInterval) {
        settingWriteRetryDelay = delay
    }
    func retryNavigationClearForTesting() { retryPendingNavigationClear() }
    func adoptConnectionForTesting(connected: Bool) -> Bool {
        guard adoptConnectionContext(nil) else { return false }
        if connected {
            return reduceRideTransport(.linkConnected(generation: rideTransportStateMachine.generation)) == .applied
        }
        return true
    }
    var rideConnectionGenerationForTesting: UInt64 { rideDeliveryConnectionGeneration }
    func clearConnectionStateForTesting() { clearConnectionState() }
    /// Registers `device` with this manager and marks the adopted link as its
    /// authenticated session, as owner authentication would. Returns the
    /// installation owner ID that the device's receipts are bound to.
    func installOwnedDeviceForTesting(
        _ device: KnownBikeComputerDevice,
        ownerKey: Data
    ) -> Data? {
        guard deviceRegistry.saveOwnerKey(ownerKey, deviceID: device.deviceID),
              let ownerID = deviceRegistry.installationOwnerID() else {
            return nil
        }
        deviceRegistry.upsert(device, makeActive: true)
        refreshKnownDevices()
        connectedDeviceID = device.deviceID
        isConnected = true
        return ownerID
    }
    func setDeregistrationConfirmationTimeoutForTesting(_ timeout: TimeInterval) {
        deregistrationConfirmationTimeout = timeout
    }

    func installRideApplicationAcknowledgementRaceForTesting(
        commandID: UUID,
        commandType: RideBLEApplicationCommandTypeV1,
        stateGeneration: UInt32,
        completion: @escaping () -> Void
    ) {
        rideDeliveryConnectionGeneration = 1
        let delivery = PendingRideBLEApplicationDelivery(
            commandID: commandID,
            commandType: commandType,
            stateGeneration: stateGeneration,
            connectionGeneration: rideDeliveryConnectionGeneration,
            memberCount: 1,
            completionHandlers: [completion],
            dropHandlers: [],
            failureHandlers: []
        )
        delivery.physicallyDispatchedMembers = [0]
        delivery.physicallyCompletedAtUptime =
            ProcessInfo.processInfo.systemUptime
        pendingRideApplicationDeliveries[commandID] = delivery
        pendingATTWrite = PendingATTWrite(
            writeID: 1,
            owner: .ride,
            peripheralID: UUID(),
            connectionGeneration: rideDeliveryConnectionGeneration,
            characteristicUUID: DeviceBLEProtocol.navigationCharacteristicUUID,
            label: "application acknowledgement race fixture",
            writeClass: .navigationSnapshot,
            byteCount: 1,
            startedAtUptime: ProcessInfo.processInfo.systemUptime,
            applicationCommandID: commandID
        )
    }

    func handleRideApplicationAcknowledgementForTesting(
        _ acknowledgement: RideBLEApplicationAcknowledgementV1
    ) {
        handleRideApplicationAcknowledgement(acknowledgement)
    }

    var hasPendingRideApplicationDeliveryForTesting: Bool {
        !pendingRideApplicationDeliveries.isEmpty
    }

    var hasPendingATTWriteForTesting: Bool {
        pendingATTWrite != nil
    }

    var navigationHasUnsettledWritesForTesting: Bool {
        navigationHasUnsettledWrites
    }

    func noteATTWriteSubmissionForTesting(
        writeID: UInt64, stage: BLEWriteSubmissionStage,
        matchingCharacteristic: Bool = true
    ) {
        guard let pending = pendingATTWrite else { return }
        noteATTWriteSubmission(
            writeID: writeID, peripheralID: pending.peripheralID,
            characteristicUUID: matchingCharacteristic ? pending.characteristicUUID
                : CBUUID(string: "FFFF"),
            stage: stage
        )
    }

    func timeoutATTWriteForTesting() {
        finishPendingATTWrite(error: nil, timedOut: true)
    }

    func ignoreATTWriteCallbackForTesting() {
        noteIgnoredATTWriteCallback(characteristicUUID: gpsPositionCharacteristicUUID)
    }

    func completeNavigationWriteForTesting(error: Error?) {
        if pendingATTWrite?.owner == .ride {
            completeNavigationWrite(error: error)
        } else if isNavigationReady, let endpoint = navigationWriteEndpoint {
            // Some queue/backpressure fixtures use this hook as the synthetic
            // transport-ready edge before any ATT write has been dispatched.
            flushPendingNavigationWrites(endpoint: endpoint)
            scheduleNavigationFlushRetryIfNeeded()
        }
    }
#endif

    private func writeDeviceData(
        _ data: Data,
        to characteristic: CBCharacteristic,
        on peripheral: CBPeripheral,
        type explicitType: CBCharacteristicWriteType? = nil
    ) {
        guard let writeType = explicitType ?? preferredWriteType(for: characteristic) else {
#if DEBUG || HOST_TESTING
            noteATTWriteSubmission(
                writeID: pendingATTWrite?.writeID, peripheralID: peripheral.identifier,
                characteristicUUID: characteristic.uuid, stage: .rejectedBeforeSubmission,
                reason: "unsupported_properties"
            )
#endif
            log("Cannot write characteristic \(characteristic.uuid): unsupported properties")
            return
        }
        guard let payload = devicePayload(
            data,
            for: characteristic.uuid,
            authenticatedWriteSession: authenticatedWriteSession
        ) else {
#if DEBUG || HOST_TESTING
            noteATTWriteSubmission(
                writeID: pendingATTWrite?.writeID, peripheralID: peripheral.identifier,
                characteristicUUID: characteristic.uuid, stage: .rejectedBeforeSubmission,
                reason: "payload_preparation_failed"
            )
#endif
            log("Cannot protect write for characteristic \(characteristic.uuid)")
            return
        }
        issuePeripheralWrite(
            payload,
            for: characteristic,
            on: peripheral,
            type: writeType
        )
    }

    /// The sole CoreBluetooth write call for the owner-iPhone transport. Auth,
    /// lease/control, and ride traffic are serialized by the same pending ATT
    /// state, while the logical queues remain separate during staged extraction
    /// from BLEManager.
    private func issuePeripheralWrite(
        _ data: Data,
        for characteristic: CBCharacteristic,
        on peripheral: CBPeripheral,
        type: CBCharacteristicWriteType
    ) {
        guard rideTransportStateMachine.phase != .recovering,
              connectedPeripheral?.identifier == peripheral.identifier else {
#if DEBUG || HOST_TESTING
            noteATTWriteSubmission(
                writeID: pendingATTWrite?.writeID, peripheralID: peripheral.identifier,
                characteristicUUID: characteristic.uuid, stage: .rejectedBeforeSubmission,
                reason: "peripheral_changed"
            )
#endif
            return
        }
        if type == .withResponse {
            guard let pending = pendingATTWrite,
                  pending.peripheralID == peripheral.identifier,
                  pending.connectionGeneration ==
                    rideDeliveryConnectionGeneration,
                  pending.characteristicUUID == characteristic.uuid else {
                assertionFailure(
                    "with-response BLE write issued outside unified writer"
                )
                return
            }
        }
#if DEBUG || HOST_TESTING
        let submissionWriteID = type == .withResponse ? pendingATTWrite?.writeID : nil
        noteATTWriteSubmission(
            writeID: submissionWriteID, peripheralID: peripheral.identifier,
            characteristicUUID: characteristic.uuid, stage: .callingCoreBluetooth
        )
#endif
        peripheral.writeValue(data, for: characteristic, type: type)
#if DEBUG || HOST_TESTING
        // Returning from writeValue proves API submission only, not radio
        // delivery. A synchronous/reentrant completion must not tag a new write.
        noteATTWriteSubmission(
            writeID: submissionWriteID, peripheralID: peripheral.identifier,
            characteristicUUID: characteristic.uuid, stage: .submitted
        )
#endif
    }

#if DEBUG || HOST_TESTING
    private func noteATTWriteSubmission(
        writeID: UInt64?, peripheralID: UUID, characteristicUUID: CBUUID,
        stage: BLEWriteSubmissionStage, reason: String? = nil
    ) {
        guard let writeID, let pending = pendingATTWrite,
              pending.writeID == writeID,
              pending.peripheralID == peripheralID,
              pending.connectionGeneration == rideDeliveryConnectionGeneration,
              pending.characteristicUUID == characteristicUUID else { return }
        pendingATTWrite?.submissionStage = stage
        let nowMs = UInt64(ProcessInfo.processInfo.systemUptime * 1_000)
        if stage == .callingCoreBluetooth {
            pendingATTWrite?.apiEntryAtUptimeMs = nowMs
        } else if stage == .submitted {
            pendingATTWrite?.apiReturnAtUptimeMs = nowMs
        }
        var fields = [
            "attemptId": String(writeID),
            "connectionGeneration": String(pending.connectionGeneration),
            "class": pending.writeClass.rawValue,
            "bytes": Self.diagnosticByteBucket(pending.byteCount),
            "phase": stage.rawValue,
        ]
        if let reason { fields["reason"] = reason }
        diagnosticsRecorder?.record(
            level: stage == .rejectedBeforeSubmission ? .warning : .info,
            category: .ble, event: "att_write_submission", fields: fields
        )
    }

    private func noteIgnoredATTWriteCallback(characteristicUUID: CBUUID) {
        ignoredATTWriteCallbacks &+= 1
        diagnosticsRecorder?.record(
            level: .warning, category: .ble, event: "att_write_callback_ignored",
            fields: [
                "attemptId": pendingATTWrite.map { String($0.writeID) } ?? "none",
                "connectionGeneration": String(rideDeliveryConnectionGeneration),
                "kind": authenticatedChannel(for: characteristicUUID).map {
                    String(describing: $0)
                } ?? "unknown",
                "reason": "unmatched_pending_write",
            ]
        )
    }
#endif

    private func flushReadyRideWritesIfPossible() {
        guard isNavigationReady,
              queuedAuthMessages.isEmpty,
              let endpoint = navigationWriteEndpoint else { return }
        flushPendingNavigationWrites(endpoint: endpoint)
        scheduleNavigationFlushRetryIfNeeded()
    }

    private static func diagnosticByteBucket(_ count: Int) -> String {
        switch count {
        case ...32: return "0-32"
        case ...64: return "33-64"
        case ...128: return "65-128"
        default: return "129+"
        }
    }

    private static func attWatchdogClass(
        owner: ATTWriteOwner,
        writeClass: NavigationWriteClass,
        applicationCommandID: UUID?
    ) -> RideBLEATTWriteClassV1 {
        if owner == .authentication { return .authentication }
        if applicationCommandID != nil { return .criticalApplication }
        switch writeClass {
        case .transfer, .settingsControl, .rideControl: return .transferControl
        case .navigationSnapshot, .gpsPosition, .route,
             .workoutTelemetry: return .replaceableSnapshot
        case .other: return .other
        }
    }

    private func devicePayload(
        _ data: Data,
        for uuid: CBUUID,
        authenticatedWriteSession: AuthenticatedBLEWriteSession?
    ) -> Data? {
        guard let authenticatedWriteSession else { return data }
        guard let channel = authenticatedChannel(for: uuid) else { return nil }
        return authenticatedWriteSession.frame(payload: data, channel: channel)
    }

    private func authenticatedChannel(for uuid: CBUUID) -> AuthenticatedBLEChannel? {
        if uuid == authCharacteristicUUID { return .auth }
        if uuid == characteristicUUID { return .navigation }
        if uuid == routeGeometryCharacteristicUUID { return .route }
        if uuid == gpsPositionCharacteristicUUID { return .gps }
        if uuid == settingsCharacteristicUUID { return .settings }
        if uuid == workoutTelemetryCharacteristicUUID { return .workout }
        if uuid == rideAutomationCharacteristicUUID { return .rideAutomation }
        if uuid == screenConfigurationCharacteristicUUID {
            return .screenConfiguration
        }
        return nil
    }

#if HOST_TESTING
    func devicePayloadForTesting(
        _ data: Data,
        for uuid: CBUUID,
        authenticatedWriteSession: AuthenticatedBLEWriteSession?
    ) -> Data? {
        devicePayload(
            data,
            for: uuid,
            authenticatedWriteSession: authenticatedWriteSession
        )
    }
#endif

    private func scheduleNavigationFlushRetryIfNeeded() {
        guard navigationWriteQueue.count > 0,
              navigationFlushRetryTimer == nil else { return }

        navigationFlushRetryTimer = Timer.scheduledOnMainActor(withTimeInterval: 0.05,
                                                         repeats: false) { [weak self] _ in
            guard let self else { return }
            self.navigationFlushRetryTimer = nil
            guard self.isNavigationReady,
                  let endpoint = self.navigationWriteEndpoint else { return }
            self.flushPendingNavigationWrites(endpoint: endpoint)
            self.scheduleNavigationFlushRetryIfNeeded()
        }
        navigationWriteQueue.noteRetryScheduled()
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: @preconcurrency CBCentralManagerDelegate {

    func centralManager(
        _ central: CBCentralManager,
        willRestoreState dict: [String: Any]
    ) {
        guard central === centralManager else { return }
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey]
            as? [CBPeripheral] ?? []
        restoreBluetoothWhenReady(
            isPoweredOn: central.state == .poweredOn,
            peripheralIdentifiers: Set(restored.map(\.identifier))
        ) {
            [weak self, weak central] in
            guard let self, let central else { return }
            self.restoreBluetoothState(central, dict: dict)
        }
    }

    private func restoreBluetoothWhenReady(
        isPoweredOn: Bool,
        peripheralIdentifiers: Set<UUID>,
        resume: @escaping () -> Void
    ) {
        // willRestoreState can precede the first powered-on callback. Issuing
        // GATT discovery at that point can silently lose the request and leave
        // authentication waiting for its timeout instead of making progress.
        pendingBluetoothRestoration = resume
        pendingRestoredPeripheralIdentifiers = peripheralIdentifiers
        if isPoweredOn {
            resumePendingBluetoothRestoration()
        } else {
            log("Deferring CoreBluetooth restoration until Bluetooth is powered on")
        }
    }

    private func resumePendingBluetoothRestoration() {
        let resume = pendingBluetoothRestoration
        pendingBluetoothRestoration = nil
        pendingRestoredPeripheralIdentifiers.removeAll()
        resume?()
    }

    private func restoreBluetoothState(
        _ central: CBCentralManager,
        dict: [String: Any]
    ) {
        // Core Bluetooth may restore a system-owned scan before this
        // instance's shadow state has observed it. Stop unconditionally at
        // the restoration boundary before accepting any connection.
        if central.isScanning {
            lastPhysicalScanStoppedAt = Date()
        }
        central.stopScan()
        stopPhysicalScan(reason: "CoreBluetooth state restoration boundary")
        guard let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey]
                as? [CBPeripheral],
              !peripherals.isEmpty else {
            log("CoreBluetooth restored without a Bike Computer peripheral")
            return
        }
        if !exclusiveWatchHandoff,
           hasActiveBLESession,
           let currentIdentifier = connectedPeripheral?.identifier {
            // A repeated restoration delivery must not replace the active
            // generation or restart its authentication deadline.
            for peripheral in peripherals
            where peripheral.identifier != currentIdentifier {
                central.cancelPeripheralConnection(peripheral)
            }
            log("Keeping the active Bike Computer connection during restoration")
            return
        }
        guard let selectedIdentifier = BLERestorationPolicy.selectedIdentifier(
            from: peripherals.map(\.identifier),
            trustedIdentifier: lastConnectedPeripheralIdentifier,
            isConnectionExclusiveOperationActive:
                exclusiveWatchHandoff
        ), let restored = peripherals.first(where: {
            $0.identifier == selectedIdentifier
        }) else {
            log("Ignoring restored connection for a non-current Bike Computer")
            for peripheral in peripherals {
                central.cancelPeripheralConnection(peripheral)
            }
            return
        }
        clearUnknownDiscoveryState()
        isOpportunisticDiscoverySuppressed = true
        if restored.state != .disconnected {
            guard adoptConnectionContext(restored) else {
                central.cancelPeripheralConnection(restored)
                return
            }
        }
        log("Restored Bike Computer connection state: \(restored.state.rawValue)")
        switch restored.state {
        case .connected:
            // CoreBluetooth preserves the physical link across process loss,
            // but this process has none of its ephemeral session keys/counters.
            // Firmware must keep rejecting plaintext on that authenticated
            // link. Confirm its teardown before creating a fresh secure session.
            log("Retiring restored link before establishing a fresh secure session")
            retireRestoredConnection(restored)
        case .connecting:
            restoredPendingConnectionGeneration = rideTransportStateMachine.generation
            updateConnectionTimeout(for: restored)
        case .disconnected:
            restoredSessionAwaitingAdvertisement = restored.identifier
            reconcileScanning(reason: "restored disconnected link needs fresh advertisement")
        case .disconnecting:
            retireRestoredConnection(restored)
        @unknown default:
            retireRestoredConnection(restored)
        }
        let restoredIdentifiersToCancel = Set(
            BLERestorationPolicy.identifiersToCancel(
                from: peripherals.map(\.identifier),
                keeping: selectedIdentifier
            )
        )
        for peripheral in peripherals
        where restoredIdentifiersToCancel.contains(peripheral.identifier) {
            central.cancelPeripheralConnection(peripheral)
        }
    }
    
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === centralManager else { return }
        handleCentralStateChange(central.state)
    }

    private func handleCentralStateChange(_ state: CBManagerState) {
        if state != .poweredOn {
            if isPureExplicitDiscoveryPhase {
                autoReconnect = false
                refreshPureExplicitDiscoveryPresentation()
            } else {
                interruptPendingPairing(String(localized: "Pairing was interrupted because Bluetooth became unavailable. Start again when Bluetooth is on."))
                explicitDiscoveryRequested = false
                isExplicitDiscoveryPausedForCandidate = false
                isPairingMode = false
            }
            pendingConnectionAfterDisconnect = nil
            pendingScannedConnectionIdentifier = nil
            pendingScannedConnectionTimeoutTimer?.invalidate()
            pendingScannedConnectionTimeoutTimer = nil
            clearUnknownDiscoveryState(
                releasingUnpresentedCandidateSuppression: true
            )
            stopPhysicalScan(reason: "Bluetooth unavailable")
        }
        switch state {
        case .poweredOn:
            centralStateDescription = "powered on"
            log("Bluetooth powered on")
            resumePendingBluetoothRestoration()
            if reconcileCancelledPendingConnectionIfDisconnected(
                reason: "Bluetooth powered on"
            ) {
                return
            }
            // Attempt to reconnect to last device, or start scanning
            if exclusiveWatchHandoff {
                stopPhysicalScan(
                    reason: "Apple Watch direct ride remains active"
                )
                log("Apple Watch direct ride owns BLE; reconnect deferred")
            } else if hasActiveBLESession {
                log("Using restored Bike Computer connection")
            } else if explicitDiscoveryRequested {
                autoReconnect = false
                refreshPureExplicitDiscoveryPresentation()
                reconcileScanning(
                    reason: "Bluetooth powered on for explicit discovery"
                )
            } else if lastConnectedPeripheralIdentifier != nil {
                reconnectToLastDevice()
            } else {
                reconcileScanning(reason: "Bluetooth powered on")
            }
            
        case .poweredOff:
            centralStateDescription = "powered off"
            log("Bluetooth powered off")
            stopPhysicalScan(reason: "Bluetooth powered off")
            clearConnectionState()
            resetReconnectionState()
            
        case .resetting:
            centralStateDescription = "resetting"
            log("Bluetooth resetting")
            stopPhysicalScan(reason: "Bluetooth resetting")
            clearConnectionState()
            
        case .unauthorized:
            centralStateDescription = "unauthorized"
            log("Bluetooth unauthorized")
            stopPhysicalScan(reason: "Bluetooth unauthorized")
            clearConnectionState()
            resetReconnectionState()
            
        case .unsupported:
            centralStateDescription = "unsupported"
            log("Bluetooth unsupported")
            stopPhysicalScan(reason: "Bluetooth unsupported")
            clearConnectionState()
            resetReconnectionState()
            
        case .unknown:
            centralStateDescription = "unknown"
            log("Bluetooth unknown state")
            stopPhysicalScan(reason: "Bluetooth state unknown")
            // The initial unknown state is part of restoration startup, not a
            // radio-loss boundary. Retire any old transport, but keep the
            // snapshot until the first usable state arrives.
            clearConnectionState(preservingPendingRestoration: true)
            
        @unknown default:
            centralStateDescription = "unknown"
            log("Bluetooth unknown state")
            stopPhysicalScan(reason: "Bluetooth entered unknown state")
            clearConnectionState()
        }
    }
    
    func centralManager(_ central: CBCentralManager,
                       didDiscover peripheral: CBPeripheral,
                       advertisementData: [String : Any],
                       rssi RSSI: NSNumber) {
        guard central === centralManager else { return }
        guard isScanning, central.isScanning else {
            log("Ignoring discovery callback after scan stop")
            return
        }
        let purpose = currentScanPurpose
        let candidate = DiscoveredBikeComputerDevice.parse(
            peripheralIdentifier: peripheral.identifier,
            localName: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name,
            manufacturerData: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
            rssi: RSSI.intValue
        )
        if purpose.discoversUnknownDevices {
            guard let activeDiscoveryGeneration,
                  unknownScanObservationGate
                    .acceptsRepeatedObservation(
                        peripheralIdentifier: peripheral.identifier,
                        generation: activeDiscoveryGeneration
                    ) else {
                log(
                    "Waiting for a repeated Device " +
                    "\(candidate.shortIdentifier) observation in this scan"
                )
                return
            }
        }
        log(
            "Observed Device \(candidate.shortIdentifier) for " +
            "\(purpose.logDescription) " +
            "(RSSI: \(RSSI))"
        )
        if purpose != .none,
           restoredSessionAwaitingAdvertisement == peripheral.identifier {
            restoredSessionAwaitingAdvertisement = nil
        }

        switch purpose {
        case .selectedPeripheral(let pendingIdentifier):
            guard BLEPendingScanPolicy.accepts(
                discoveredIdentifier: peripheral.identifier,
                pendingIdentifier: pendingIdentifier
            ) else {
                log("Ignoring non-selected Bike Computer during selected-device scan")
                return
            }
            discoveredPeripherals[peripheral.identifier] = peripheral
            pendingScannedConnectionIdentifier = nil
            pendingScannedConnectionTimeoutTimer?.invalidate()
            pendingScannedConnectionTimeoutTimer = nil
            pairingStatusMessage = nil
            connectToPeripheral(peripheral)
        case .explicitDiscovery:
            discoveredPeripherals[peripheral.identifier] = peripheral
            BLEExplicitDiscoveryPolicy.merge(candidate, into: &discoveredDevices)
            pairingStatusMessage = discoveredDevices.isEmpty ? String(localized: "Looking for a Bicino nearby…") : nil
        case .opportunisticDiscovery:
            guard let activeDiscoveryGeneration else {
                log("Ignoring opportunistic observation without an active generation")
                return
            }
            let observation = BLEDiscoveryObservation(
                device: candidate,
                generation: activeDiscoveryGeneration
            )
            guard BLEOpportunisticCandidatePolicy.isEligible(
                observation,
                activeGeneration: activeDiscoveryGeneration,
                knownDevices: knownDevices,
                // Core Bluetooth delivered this callback from the service-
                // filtered scan started by this manager.
                serviceMatched: true
            ) else {
                log("Device \(candidate.shortIdentifier) is not eligible for automatic setup")
                return
            }
            discoveredPeripherals[peripheral.identifier] = peripheral
            opportunisticObservations[peripheral.identifier] = observation
            scheduleOpportunisticCandidateSelection(
                generation: activeDiscoveryGeneration
            )
        case .trustedReconnect(let trustedIdentifier):
            guard peripheral.identifier == trustedIdentifier else {
                log("Ignoring non-current Bike Computer during trusted reconnect")
                return
            }
            connectToPeripheral(peripheral)
            signalStrength = RSSI.intValue
        case .none:
            log("Ignoring discovery callback without an active scan purpose")
        }
    }
    
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === centralManager else { return }
        if pendingBluetoothRestoration != nil,
           pendingRestoredPeripheralIdentifiers.contains(peripheral.identifier) {
            // A restored pending connection may complete before readiness is
            // delivered. Replay will inspect its new state; do not cancel it
            // merely because adoption has intentionally been deferred.
            log("Deferring restored connection callback until Bluetooth is powered on")
            return
        }
        if connectedPeripheral?.identifier == peripheral.identifier {
            cancelledPendingConnectionGeneration = nil
        }
        guard BLELocalForgetPolicy.acceptsCallback(
            peripheralIdentifier: peripheral.identifier,
            currentIdentifier: connectedPeripheral?.identifier,
            forgottenIdentifiers: locallyForgottenPeripheralIdentifiers
        ) else {
            log("Cancelling a late connection for a locally forgotten Bike Computer")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard connectedPeripheral?.identifier == peripheral.identifier else {
            log("Ignoring connection callback for a non-current Bike Computer")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard !exclusiveWatchHandoff else {
            log("Cancelling a late iPhone connection during Watch-direct handoff")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        if rideTransportStateMachine.phase == .recovering {
            log("Cancelling a late connection callback on a recovering generation")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        stopPhysicalScan(reason: "Bike Computer connected")
        clearUnknownDiscoveryState(
            keepingCandidate: NearbyBicinoPresentationPolicy
                .shouldRetainCandidateDuringConnection(
                    discoveryOrigin: pairingDiscoveryOrigin,
                    hasPendingPairingSession: pendingPairingSession != nil
                )
        )
        log("Connected to: \(peripheral.name ?? "Unknown")")
        transportLinkConnectedUptime = ProcessInfo.processInfo.systemUptime
        diagnosticsRecorder?.record(
            category: .ble,
            event: "transport_connected",
            fields: ["connectionState": "connected"]
        )
        guard reduceRideTransport(.linkConnected(
            generation: rideTransportStateMachine.generation
        )) == .applied else { return }

        connectionTimeoutTimer?.invalidate()
        connectionTimeoutTimer = nil
        isConnecting = false
        isConnected = false
        isNavigationReady = false
        lastSentPhoneBatteryPercent = nil
        lastSentPhoneBatteryCharging = nil
        peripheralName = peripheral.name ?? DeviceOwnershipProtocol.unregisteredDeviceName
        startMonitoringRSSI()
        startAuthenticationTimeout(for: peripheral)
        
        // Reset reconnection state on successful connection (Optimization #14)
        resetReconnectionState()
        
        // Discover services
        peripheral.discoverServices([serviceUUID, deviceInformationServiceUUID])
    }
    
    func centralManager(_ central: CBCentralManager, 
                       didDisconnectPeripheral peripheral: CBPeripheral, 
                       error: Error?) {
        guard central === centralManager else { return }
        guard connectedPeripheral?.identifier == peripheral.identifier else {
            log("Ignoring disconnect callback for a non-current Bike Computer")
            return
        }
        locallyForgottenPeripheralIdentifiers.remove(peripheral.identifier)
        disconnectScreenClients()
        cancelServiceChangeReconnect()
        log("Disconnected from: \(peripheral.name ?? "Unknown")")
        transportLinkLostUptime = ProcessInfo.processInfo.systemUptime
        
        if let error = error {
            log("Disconnect error: \(error.localizedDescription)")
        }
        noteBondLossIfReported(error, peripheral: peripheral)
        // Consume the release-race attribution on this link's one callback.
        let yieldedToWatch = exclusiveWatchHandoff ||
            watchDirectHandoffDisconnectPeripheralID == peripheral.identifier
        watchDirectHandoffDisconnectPeripheralID = nil
        diagnosticsRecorder?.record(
            level: error == nil ? .info : .warning,
            category: .ble,
            event: "transport_disconnected",
            fields: [
                "connectionState": "disconnected",
                // A nil CoreBluetooth error does not identify the initiator.
                // Watch-direct preparation explicitly cancels our phone link.
                "reason": error != nil ? "transport_error"
                    : yieldedToWatch ? "watch_direct_handoff" : "connection_ended",
            ]
        )
        _ = reduceRideTransport(.disconnected(
            generation: rideTransportStateMachine.generation
        ))
        
        isConnected = false
        isConnecting = false
        supportsDeviceSettings = false
        supportsAutomaticDisplayOff = false
        supportsDisplayInactivityTimeouts = false
        hardwareLabel = ""
        deviceInformation.removeAll()
        connectedPeripheral = nil
        navigationCharacteristic = nil
        authCharacteristic = nil
        routeGeometryCharacteristic = nil
        gpsPositionCharacteristic = nil
        settingsCharacteristic = nil
        workoutTelemetryCharacteristic = nil
        rideAutomationCharacteristic = nil
        navigationWriteEndpoint = nil
        isNavigationReady = false
        deviceGPSOverrideToken = nil
        clearTransferState()
        deviceHasSDCard = nil
        deviceMapStateKnown = false
        deviceMapFoundForCurrentLocation = nil
        supportsDeviceMapLibrary = false
        deviceMapBlockCount = 0
        pendingAuthNonce = nil
        authFlowState = .idle
        authenticatedWriteSession = nil
        ownerAuthenticationUsesProvisionalKey = false
        queuedAuthMessages.removeAll()
        authInfoFallbackTimer?.invalidate()
        authInfoFallbackTimer = nil
        authInfoAttempts = 0
        deviceOperationTimeoutTimer?.invalidate()
        deviceOperationTimeoutTimer = nil
        advanceRideDeliveryConnectionGeneration(notifyFailure: true)
        resetNavigationWriteResponseWait()
        navigationWriteQueue.removeAll()
        lastSentPhoneBatteryPercent = nil
        lastSentPhoneBatteryCharging = nil
        connectionTimeoutTimer?.invalidate()
        connectionTimeoutTimer = nil
        stopMonitoringRSSI()
        connectedDeviceID = nil

        settlePendingDeviceOperationAfterLinkLoss()

        if let nextIdentifier = BLEPendingHandoffPolicy.consume(
            &pendingConnectionAfterDisconnect
        ) {
            if restoredSessionAwaitingAdvertisement == nextIdentifier {
                // CoreBluetooth confirms only this app's local cancellation.
                // This single-link firmware advertises after resetting its
                // secure session, so wait for that evidence before connecting.
                reconcileScanning(reason: "restored local disconnect awaits bike advertisement")
                return
            }
            connectDiscoveredPeripheral(identifier: nextIdentifier)
            return
        }

        if resumeExplicitDiscoveryAfterTransportEnded(
            reason: "confirmed disconnect completed before explicit discovery"
        ) {
            return
        }

        if pendingPairingSession != nil && pairingError == nil {
            pairingPrompt = nil
            pairingStatusMessage = nil
            pairingError = String(localized: "Pairing was interrupted. Cancel and add the Bicino again.")
        }

        if suppressNextReconnect {
            suppressNextReconnect = false
            log("Suppressing reconnect after auth write failure")
            return
        }
        
        // Auto-reconnect if enabled with exponential backoff
        if autoReconnect {
            scheduleReconnectWithBackoff()
        }
    }
    
    // MARK: - Exponential Backoff Reconnection (Optimization #14)
    
    private func scheduleReconnectWithBackoff() {
        reconnectTimer?.invalidate()

        guard autoReconnect else { return }
        // Keep a CoreBluetooth operation active while the app is suspended;
        // run-loop timers alone cannot provide durable background reconnect.
        reconcileScanning(reason: "trusted reconnect backoff scheduled")
        let delay = BLEReconnectBackoff.delay(
            attempt: reconnectAttempts,
            base: baseReconnectDelay,
            maximum: maxReconnectDelay
        )
        reconnectAttempts = min(reconnectAttempts + 1, 30)
        
        log("Reconnection attempt \(reconnectAttempts) in \(String(format: "%.1f", delay))s")
        
        reconnectTimer = Timer.scheduledOnMainActor(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.reconnectToLastDevice()
        }
    }
    
    private func resetReconnectionState() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        reconnectAttempts = 0
    }

    private func noteBondLossIfReported(_ error: Error?, peripheral: CBPeripheral) {
        guard BLEBondLossPolicy.indicatesLostBond(error),
              let deviceID = deviceRegistry.devices.first(where: {
                  $0.peripheralIdentifier == peripheral.identifier
              })?.deviceID else { return }
        if bluetoothPairingLostDeviceID != deviceID {
            log("Bicino lost its Bluetooth pairing with this iPhone; Forget This Device is needed")
            diagnosticsRecorder?.record(
                level: .warning,
                category: .ble,
                event: "connection_failed",
                fields: ["reason": "bond_lost"]
            )
        }
        bluetoothPairingLostDeviceID = deviceID
    }

    private func stopMonitoringRSSI() {
        rssiTimer?.invalidate()
        rssiTimer = nil
    }
    
    func centralManager(_ central: CBCentralManager, 
                       didFailToConnect peripheral: CBPeripheral, 
                       error: Error?) {
        guard central === centralManager else { return }
        guard connectedPeripheral?.identifier == peripheral.identifier else {
            log("Ignoring connection failure for a non-current Bike Computer")
            return
        }
        locallyForgottenPeripheralIdentifiers.remove(peripheral.identifier)
        log("Failed to connect to: \(peripheral.name ?? "Unknown")")
        diagnosticsRecorder?.record(
            level: .warning,
            category: .ble,
            event: "connection_failed",
            fields: ["reason": "transport_error"]
        )
        _ = reduceRideTransport(.failed(
            generation: rideTransportStateMachine.generation,
            reason: .connectionFailed
        ))
        _ = reduceRideTransport(.disconnected(
            generation: rideTransportStateMachine.generation
        ))
        clearConnectionState()
        
        if let error = error {
            log("Connection error: \(error.localizedDescription)")
        }
        noteBondLossIfReported(error, peripheral: peripheral)

        if let nextIdentifier = BLEPendingHandoffPolicy.consume(
            &pendingConnectionAfterDisconnect
        ) {
            connectDiscoveredPeripheral(identifier: nextIdentifier)
            return
        }

        if resumeExplicitDiscoveryAfterTransportEnded(
            reason: "connection failure returned to explicit discovery"
        ) {
            return
        }
        
        if pendingPairingSession != nil {
            pairingError = String(localized: "Could not connect to that Bicino.")
        } else if autoReconnect {
            scheduleReconnectWithBackoff()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: @preconcurrency CBPeripheralDelegate {
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard BLELocalForgetPolicy.acceptsCallback(
            peripheralIdentifier: peripheral.identifier,
            currentIdentifier: connectedPeripheral?.identifier,
            forgottenIdentifiers: locallyForgottenPeripheralIdentifiers
        ) else {
            return
        }
        if let error = error {
            log("Error discovering services: \(error.localizedDescription)")
            return
        }
        
        guard let services = peripheral.services else { return }
        
        for service in services {
            log("Discovered service: \(service.uuid)")
            
            if service.uuid == serviceUUID {
                log("Discovering all BikeComputer service characteristics")
                peripheral.discoverCharacteristics(nil, for: service)
            }
            if service.uuid == deviceInformationServiceUUID {
                log("Discovering Device Information characteristics")
                peripheral.discoverCharacteristics([
                    modelNumberCharacteristicUUID,
                    firmwareRevisionCharacteristicUUID,
                    hardwareRevisionCharacteristicUUID,
                    manufacturerNameCharacteristicUUID
                ], for: service)
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral,
                   didModifyServices invalidatedServices: [CBService]) {
        guard BLELocalForgetPolicy.acceptsCallback(
            peripheralIdentifier: peripheral.identifier,
            currentIdentifier: connectedPeripheral?.identifier,
            forgottenIdentifiers: locallyForgottenPeripheralIdentifiers
        ) else {
            return
        }
        // A link that is already ending has its own plan for what follows,
        // and the next connection discovers the new table anyway.
        guard peripheral.state == .connected else { return }
        applyServiceChange(
            to: peripheral,
            invalidatedCount: invalidatedServices.count
        )
    }

    private func applyServiceChange(
        to peripheral: CBPeripheral,
        invalidatedCount: Int,
        ignoringLimit: Bool = false
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        serviceChangeReconnectUptimes = BLEServiceChangePolicy.recentReconnects(
            serviceChangeReconnectUptimes,
            now: now
        )
        switch BLEServiceChangePolicy.action(
            reconnectsAutomatically: autoReconnect && pendingPairingSession == nil,
            recentReconnects: ignoringLimit ? [] : serviceChangeReconnectUptimes,
            now: now,
            invalidatedServices: invalidatedCount > 0
        ) {
        case .reconnect:
            // The characteristics of this session may be gone. The ordinary
            // disconnect path clears them and connects again.
            log("Bicino's services changed (\(invalidatedCount) invalidated); reconnecting to discover them again")
            serviceChangeReconnectUptimes.append(now)
            centralManager.cancelPeripheralConnection(peripheral)
        case .reconnectByHandoff:
            // Adding a Bicino has no reconnect of its own. The disconnect
            // path connects to the pending identifier before it would report
            // the pairing as interrupted.
            log("Bicino's services changed (\(invalidatedCount) invalidated); connecting again to discover them")
            serviceChangeReconnectUptimes.append(now)
            restartPairingForNewConnection(to: peripheral)
            pendingConnectionAfterDisconnect = peripheral.identifier
            centralManager.cancelPeripheralConnection(peripheral)
        case .reconnectLater(let delay):
            guard serviceChangeReconnectTimer == nil else { return }
            log("Bicino's services keep changing (\(invalidatedCount) invalidated); reconnecting in \(String(format: "%.0f", delay))s")
            serviceChangeWaitInvalidatedCount = invalidatedCount
            serviceChangeReconnectTimer = Timer.scheduledOnMainActor(withTimeInterval: delay, repeats: false) { [weak self, weak peripheral] _ in
                self?.finishServiceChangeWait(for: peripheral, ignoringLimit: false)
            }
            holdBackgroundTimeForServiceChangeWait()
        case .keepConnection:
            log("Bicino's services keep changing (none invalidated); keeping this connection")
        }
    }

    private func finishServiceChangeWait(
        for peripheral: CBPeripheral?,
        ignoringLimit: Bool
    ) {
        let invalidatedCount = serviceChangeWaitInvalidatedCount
        cancelServiceChangeReconnect()
        guard let peripheral,
              connectedPeripheral?.identifier == peripheral.identifier,
              peripheral.state == .connected else { return }
        applyServiceChange(
            to: peripheral,
            invalidatedCount: invalidatedCount,
            ignoringLimit: ignoringLimit
        )
    }

    private func cancelServiceChangeReconnect() {
        serviceChangeReconnectTimer?.invalidate()
        serviceChangeReconnectTimer = nil
        serviceChangeWaitInvalidatedCount = 0
#if canImport(UIKit) && !HOST_TESTING
        if serviceChangeBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(serviceChangeBackgroundTask)
            serviceChangeBackgroundTask = .invalid
        }
#endif
    }

    /// A run-loop timer does not fire while the app is suspended. Ask for
    /// background time for the wait, and reconnect at once if iOS ends it
    /// first: one early reconnect is better than a session left on services
    /// iOS has withdrawn.
    private func holdBackgroundTimeForServiceChangeWait() {
#if canImport(UIKit) && !HOST_TESTING
        guard serviceChangeBackgroundTask == .invalid else { return }
        serviceChangeBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "Reconnect after Bicino service change"
        ) { [weak self] in
            // UIKit calls this synchronously on the main thread, and the
            // task must end before it returns.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.log("Background time for the service-change wait ended; reconnecting now")
                self.finishServiceChangeWait(
                    for: self.connectedPeripheral,
                    ignoringLimit: true
                )
            }
        }
#endif
    }

    /// The Bicino issues a new comparison code on each connection, so a code
    /// or confirmation from the connection being replaced cannot continue.
    private func restartPairingForNewConnection(to peripheral: CBPeripheral) {
        guard pendingPairingSession != nil,
              ownershipLifecycle.restartPairing(for: peripheral.identifier) else {
            return
        }
        if let deviceID = pendingPairingMaterial?.deviceID,
           !deviceRegistry.isProvisionalOwnerKeyConfirmed(deviceID: deviceID) {
            deviceRegistry.removeProvisionalOwnerKey(deviceID: deviceID)
        }
        pendingPairingMaterial = nil
        pairingPrompt = nil
        isPairingConfirmationSubmitting = false
        if let name = pendingPairingCandidate?.advertisedName {
            pairingStatusMessage = String(localized: "Connecting to \(name)…")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                   didDiscoverCharacteristicsFor service: CBService,
                   error: Error?) {
        guard BLELocalForgetPolicy.acceptsCallback(
            peripheralIdentifier: peripheral.identifier,
            currentIdentifier: connectedPeripheral?.identifier,
            forgottenIdentifiers: locallyForgottenPeripheralIdentifiers
        ) else {
            return
        }
        if let error = error {
            log("Error discovering characteristics: \(error.localizedDescription)")
            return
        }
        
        guard let characteristics = service.characteristics else { return }
        
        for characteristic in characteristics {
            log("Discovered characteristic: \(characteristic.uuid) props=\(characteristic.properties.debugDescription)")

            if service.uuid == deviceInformationServiceUUID,
               characteristic.properties.contains(.read) {
                peripheral.readValue(for: characteristic)
                continue
            }
            
            if characteristic.uuid == characteristicUUID {
                guard preferredWriteType(for: characteristic) != nil else {
                    log("Navigation characteristic is not writable")
                    continue
                }

                navigationCharacteristic = characteristic
                if characteristic.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
                beginAuthenticationIfReady(for: peripheral, source: "navigation characteristic")
                scheduleAuthenticationRetry(for: peripheral)
            }

            if characteristic.uuid == authCharacteristicUUID {
                authCharacteristic = characteristic
                if characteristic.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: characteristic)
                    scheduleAuthenticationRetry(for: peripheral)
                } else {
                    beginAuthenticationIfReady(for: peripheral, source: "auth characteristic")
                    scheduleAuthenticationRetry(for: peripheral)
                }
            }

            if characteristic.uuid == routeGeometryCharacteristicUUID {
                guard preferredWriteType(for: characteristic) != nil else {
                    log("Route geometry characteristic is not writable")
                    continue
                }
                routeGeometryCharacteristic = characteristic
            }

            if characteristic.uuid == gpsPositionCharacteristicUUID {
                guard preferredWriteType(for: characteristic) != nil else {
                    log("GPS characteristic is not writable")
                    continue
                }
                gpsPositionCharacteristic = characteristic
            }

            if characteristic.uuid == settingsCharacteristicUUID {
                guard preferredWriteType(for: characteristic) != nil else {
                    log("Settings characteristic is not writable")
                    continue
                }
                settingsCharacteristic = characteristic
                supportsDeviceSettings = true
            }

            if characteristic.uuid == workoutTelemetryCharacteristicUUID {
                guard preferredWriteType(for: characteristic) != nil else {
                    log("Workout telemetry characteristic is not writable")
                    continue
                }
                workoutTelemetryCharacteristic = characteristic
            }

            if characteristic.uuid == rideAutomationCharacteristicUUID {
                guard preferredWriteType(for: characteristic) != nil else {
                    log("Ride automation characteristic is not writable")
                    continue
                }
                rideAutomationCharacteristic = characteristic
                if characteristic.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            }

            if characteristic.uuid == screenConfigurationCharacteristicUUID {
                guard characteristic.properties.contains(.write),
                      characteristic.properties.contains(.notify) else {
                    log("Screen configuration characteristic requires acknowledged writes and notifications")
                    continue
                }
                screenConfigurationCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                   didUpdateNotificationStateFor characteristic: CBCharacteristic,
                   error: Error?) {
        guard BLELocalForgetPolicy.acceptsCallback(
            peripheralIdentifier: peripheral.identifier,
            currentIdentifier: connectedPeripheral?.identifier,
            forgottenIdentifiers: locallyForgottenPeripheralIdentifiers
        ) else {
            return
        }
        if let error = error {
            log("Error updating notifications: \(error.localizedDescription)")
            return
        }

        if characteristic.uuid == authCharacteristicUUID {
            beginAuthenticationIfReady(for: peripheral, source: "notify enabled")
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard BLELocalForgetPolicy.acceptsCallback(
            peripheralIdentifier: peripheral.identifier,
            currentIdentifier: connectedPeripheral?.identifier,
            forgottenIdentifiers: locallyForgottenPeripheralIdentifiers
        ) else {
            return
        }
        flushAuthMessageQueue()
        guard isNavigationReady, let endpoint = navigationWriteEndpoint else { return }
        log("BLE transport ready; pending writes=\(navigationWriteQueue.count)")
        flushPendingNavigationWrites(endpoint: endpoint)
        scheduleNavigationFlushRetryIfNeeded()
    }
    
    func peripheral(_ peripheral: CBPeripheral, 
                   didWriteValueFor characteristic: CBCharacteristic, 
                   error: Error?) {
#if DEBUG || HOST_TESTING
        let delegateEntryMs = UInt64(ProcessInfo.processInfo.systemUptime * 1_000)
#endif
        guard BLELocalForgetPolicy.acceptsCallback(
            peripheralIdentifier: peripheral.identifier,
            currentIdentifier: connectedPeripheral?.identifier,
            forgottenIdentifiers: locallyForgottenPeripheralIdentifiers
        ) else {
            return
        }
        guard let pending = pendingATTWrite,
              pending.peripheralID == peripheral.identifier,
              pending.connectionGeneration == rideDeliveryConnectionGeneration,
              pending.characteristicUUID == characteristic.uuid else {
            log("Ignored stale or unmatched BLE write callback")
#if DEBUG || HOST_TESTING
            noteIgnoredATTWriteCallback(characteristicUUID: characteristic.uuid)
#endif
            return
        }
 #if DEBUG || HOST_TESTING
        pendingATTWrite?.delegateEntryAtUptimeMs = delegateEntryMs
 #endif
        if let error = error {
            log("Error writing characteristic \(characteristic.uuid): \(error.localizedDescription); props=\(characteristic.properties.debugDescription)")
            if pending.owner == .authentication {
                authWriteCompleted(error: error, peripheral: peripheral)
            } else {
                completeNavigationWrite(error: error)
            }
            return
        }

        if pending.owner == .authentication {
            authWriteCompleted(error: nil, peripheral: peripheral)
        } else {
            completeNavigationWrite(error: nil)
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, 
                   didUpdateValueFor characteristic: CBCharacteristic, 
                   error: Error?) {
        guard BLELocalForgetPolicy.acceptsCallback(
            peripheralIdentifier: peripheral.identifier,
            currentIdentifier: connectedPeripheral?.identifier,
            forgottenIdentifiers: locallyForgottenPeripheralIdentifiers
        ) else {
            log("Ignored late value from a locally forgotten Bike Computer")
            return
        }
        if let error = error {
            log("Error reading characteristic: \(error.localizedDescription)")
            return
        }
        
        guard rideTransportStateMachine.phase != .recovering,
              let data = characteristic.value else { return }

        if characteristic.uuid == authCharacteristicUUID {
            handleAuthResponse(data, peripheral: peripheral, characteristic: characteristic)
            return
        }

        if characteristic.uuid == characteristicUUID {
            let isProtectedFrame = data.count >= 2 && data[0] == 0x52 && data[1] == 0x32
            let isAuthenticated: Bool
            if case .authenticated = authFlowState {
                isAuthenticated = true
            } else {
                isAuthenticated = false
            }
            guard BLENavigationNotificationPolicy.accepts(
                isAuthenticated: isAuthenticated,
                isLegacyDevice: connectedDeviceID?.hasPrefix("legacy:") == true,
                hasProtectedSession: authenticatedWriteSession != nil,
                isProtectedFrame: isProtectedFrame
            ) else {
                log("Rejected navigation notification outside its authenticated transport")
                return
            }
            let notificationData: Data
            if let authenticatedWriteSession {
                guard isProtectedFrame,
                      let plaintext = authenticatedWriteSession
                        .notificationPayload(
                            from: data,
                            channel: .navigation
                        ) else {
                    log("Rejected unauthenticated navigation notification")
                    return
                }
                notificationData = plaintext
            } else {
                notificationData = data
            }
            if handleNavigationCharacteristicNotification(notificationData) {
                return
            }
        }

        if characteristic.uuid == rideAutomationCharacteristicUUID {
            guard isNavigationReady,
                  supportsRideAutomation,
                  let authenticatedWriteSession,
                  let payload = authenticatedWriteSession.notificationPayload(
                    from: data,
                    channel: .rideAutomation
                  ),
                  let frame = RideAutomationFrame(payload) else {
                log("Rejected invalid or unauthenticated ride automation notification")
                return
            }
            onRideAutomationFrame?(frame)
            return
        }

        if characteristic.uuid == screenConfigurationCharacteristicUUID {
            guard isNavigationReady,
                  supportsScreenConfiguration,
                  let deviceID = connectedDeviceID,
                  let authenticatedWriteSession,
                  let payload = authenticatedWriteSession.notificationPayload(
                    from: data,
                    channel: .screenConfiguration
                  ) else {
                log("Rejected invalid or unauthenticated screen configuration notification")
                return
            }
            if deviceScreenActivationClient.receive(payload) {
                return
            }
            deviceScreenConfigurationController.receive(
                payload,
                deviceID: deviceID,
                generation: rideDeliveryConnectionGeneration
            )
            return
        }

        if [modelNumberCharacteristicUUID,
            firmwareRevisionCharacteristicUUID,
            hardwareRevisionCharacteristicUUID,
            manufacturerNameCharacteristicUUID].contains(characteristic.uuid),
           let value = String(data: data.trimmedTrailingNullsAndWhitespace, encoding: .utf8),
           !value.isEmpty {
            deviceInformation[characteristic.uuid] = value
            updateHardwareLabel()
            log("Device information \(characteristic.uuid): \(value)")
            return
        }
        
        if let string = String(data: data, encoding: .utf8) {
            log("Received from ESP32: \(string)")
        }
    }

    private func updateHardwareLabel() {
        hardwareLabel = DeviceBLEProtocol.hardwareLabel(
            model: deviceInformation[modelNumberCharacteristicUUID],
            hardware: deviceInformation[hardwareRevisionCharacteristicUUID]
        )
    }

    private func updateWorkoutTelemetryCapability(_ supported: Bool) {
        if !supported {
            // A capability downgrade is an authorization boundary for health
            // telemetry. Frames admitted while bit 7 was present must not
            // survive backpressure and transmit after that boundary changes.
            navigationWriteQueue.removePendingWrites(
                withCoalescingKey:
                    DeviceBLEProtocol.workoutTelemetryCoreCoalescingKey
            )
            navigationWriteQueue.removePendingWrites(
                withCoalescingKey:
                    DeviceBLEProtocol.workoutTelemetryExtendedCoalescingKey
            )
        }
        supportsWorkoutTelemetry = supported
    }

    private func rejectDeviceCapabilities(_ message: String) {
        supportsDeviceSounds = false
        supportsAutomaticDisplayOff = false
        supportsDisplayInactivityTimeouts = false
        supportsPowerButtonHonk = false
        supportsPowerButtonHonkAcknowledgement = false
        supportsIndependentMapProfiles = false
        supportsExtendedMapVisibility = false
        supportsBirdsEyeMapNavigation = false
        supportsBirdsEyeMapNavigationPerspective = false
        supportsBirdsEyeMapNavigationStrongerPerspective = false
        supportsBatteryStatusScreen = false
        supportsDestinationPicker = false
        supportsStreetLabels = false
        supports3DBuildings = false
        supportsMapPois = false
        supportsMapNavigationOrientation = false
        navigationBatterySaving = nil
        mapTheme = nil
        supportsTerrainExperiments = false
        supportsNavigation3DTerrain = false
        supportsFineHillshade = false
        supportsTopographicContours = false
        supportsGroupRiders = false
        supportsFriendMarkerScale = false
        supportsClockScreen = false
        supportsRouteElevation = false
        supportsRouteReferenceTrack = false
        supportsScreenActivation = false
        supportsDeviceLanguage = false
        deviceLanguageRecord = nil
        supportsRideAutomation = false
        supportsExplicitInvalidGPSHeading = false
        supportsScopedWatchController = false
        watchControllerIDHex = nil
        hasReceivedWatchControllerStatus = false
        supportsRemoteDeviceDebug = false
        supportsGPSPositionQualityV1 = false
        supportsRendererDiagnostics = false
        supportsRendererBenchmarkSample = false
        supportsRideDiagnostics = false
        supportsDetailedRideDiagnostics = false
        diagnosticsCaptureStatus = nil
        diagnosticsLiveTail = nil
        supportsRideDeliveryAcknowledgement = false
        firmwareAdvertisesWorldRadio = false
        supportsScreenConfiguration = false
        supportsWatchGPSMotionEvidenceV1 = false
        supportsWorkoutZonesV1 = false
        workoutZoneSequence = 0
        cancelPendingRideApplicationDeliveries(notifyFailure: true)
        rendererDiagnosticsChunks.reset()
        rendererDiagnosticsSnapshotJSON = nil
        rendererDiagnosticsStatus = "invalid capabilities"
        updateWorkoutTelemetryCapability(false)
        displayMetadata = nil
        positionSourceMetadata = nil
        capabilitiesAreProvisional = false
        hasReceivedDeviceCapabilities = false
        hasSentScreenSettingsForConnection = false
        hasSentAutomaticDisplayOffForConnection = false
        hasSentDisplayInactivityTimeoutsForConnection = false
        hasSentFriendMarkerScaleForConnection = false
        lastSentLocalTimeSetting = nil
        lastSentDeviceLanguage = nil
        hasSentMapProfileForConnection = false
        hasSentMapNavigationProfileForConnection = false
        clearPendingPowerButtonHonkConfiguration()
        _ = reduceRideTransport(.failed(
            generation: rideTransportStateMachine.generation,
            reason: .capabilityRejected
        ))
        log(message)
    }

    @discardableResult
    func handleDeviceCapabilitiesNotification(_ data: Data) -> Bool {
        guard data.count >= 4,
              let prefix = String(data: data.prefix(4), encoding: .utf8),
              prefix == DeviceBLEProtocol.deviceCapabilitiesPrefix ||
                prefix == DeviceBLEProtocol.deviceCapabilitiesV2Prefix else {
            return false
        }

        let flags: UInt32
        let legacyExtendedFlags: UInt8
        let powerButtonConfig: Data?
        var parsedDisplay: DeviceDisplayMetadata?
        var parsedPositionSource: DevicePositionSourceMetadata?
        var parsedNavigationBatterySaving: Bool?
        var parsedMapTheme: RideBLEMapThemeV1?
        var parsedDeviceLanguage: DeviceLanguageRecordV1?
        var screenConfigurationCapabilities:
            DeviceScreenConfigurationCapabilities? = nil
        var extendedFeatureFlags: UInt32 = 0
        if prefix == DeviceBLEProtocol.deviceCapabilitiesPrefix {
            guard data.count == 5 || data.count == 6 ||
                    data.count == 8 || data.count == 9 else {
                rejectDeviceCapabilities("Received invalid device capabilities payload")
                return true
            }
            flags = UInt32(data[4])
            legacyExtendedFlags = data.count == 6
                ? data[5]
                : (data.count == 9 ? data[8] : 0)
            powerButtonConfig = data.count >= 8
                ? data.subdata(in: 5..<8)
                : nil
        } else {
            guard data.count >= 9, data[4] == 1 else {
                rejectDeviceCapabilities("Received invalid CAP2 header")
                return true
            }
            flags = UInt32(data[5]) |
                (UInt32(data[6]) << 8) |
                (UInt32(data[7]) << 16) |
                (UInt32(data[8]) << 24)
            var offset = 9
            var seenTypes = Set<UInt8>()
            var parsedPowerConfig: Data?
            var valid = true
            while offset < data.count {
                guard offset + 2 <= data.count else {
                    valid = false
                    break
                }
                let type = data[offset]
                let length = Int(data[offset + 1])
                offset += 2
                guard !seenTypes.contains(type), offset + length <= data.count else {
                    valid = false
                    break
                }
                seenTypes.insert(type)
                if type == 1 {
                    guard length == 3 else {
                        valid = false
                        break
                    }
                    parsedPowerConfig = data.subdata(in: offset..<(offset + length))
                } else if type == RideBLEGeneratedProtocolV1.extendedFeatureTLVType {
                    guard length == 4 else {
                        valid = false
                        break
                    }
                    extendedFeatureFlags = UInt32(data[offset]) |
                        (UInt32(data[offset + 1]) << 8) |
                        (UInt32(data[offset + 2]) << 16) |
                        (UInt32(data[offset + 3]) << 24)
                } else if type == RideBLEGeneratedProtocolV1.boardDisplayTLVType {
                    guard let metadata = DeviceDisplayMetadata(payload:
                        data.subdata(in: offset..<(offset + length))) else {
                        valid = false
                        break
                    }
                    parsedDisplay = metadata
                } else if type == RideBLEGeneratedProtocolV1.positionSourceTLVType {
                    guard let metadata = DevicePositionSourceMetadata(payload:
                        data.subdata(in: offset..<(offset + length))) else {
                        valid = false
                        break
                    }
                    parsedPositionSource = metadata
                } else if type == RideBLEGeneratedProtocolV1.navigationBatterySavingTLVType {
                    guard length == Int(RideBLEGeneratedProtocolV1.navigationBatterySavingPayloadBytes),
                          data[offset] <= 1 else {
                        valid = false
                        break
                    }
                    parsedNavigationBatterySaving = data[offset] == 1
                } else if type == RideBLEGeneratedProtocolV1.mapThemeTLVType {
                    guard length == Int(RideBLEGeneratedProtocolV1.mapThemePayloadBytes) else {
                        valid = false
                        break
                    }
                    // A theme this app cannot name hides the choice, not the Bicino.
                    parsedMapTheme = RideBLEMapThemeV1(rawValue: data[offset])
                } else if type == RideBLEGeneratedProtocolV1.deviceLanguageTLVType {
                    guard let record = DeviceLanguageRecordV1(payload:
                        data.subdata(in: offset..<(offset + length))) else {
                        valid = false
                        break
                    }
                    parsedDeviceLanguage = record
                } else if type == RideBLEGeneratedProtocolV1
                    .screenConfigurationCapabilityTLVType {
                    guard let parsed = DeviceScreenConfigurationCapabilities(
                        tlvValue: data.subdata(in: offset..<(offset + length))
                    ) else {
                        valid = false
                        break
                    }
                    screenConfigurationCapabilities = parsed
                }
                offset += length
            }
            guard valid, offset == data.count else {
                rejectDeviceCapabilities("Received invalid CAP2 TLV payload")
                return true
            }
            legacyExtendedFlags = 0
            powerButtonConfig = parsedPowerConfig
        }

        let advertisesDisplay = extendedFeatureFlags &
            RideBLEGeneratedProtocolV1.extendedBoardDisplayMetadataFeature != 0
        guard advertisesDisplay == (parsedDisplay != nil) else {
            rejectDeviceCapabilities("Received inconsistent display capabilities")
            return true
        }
        displayMetadata = parsedDisplay
        let advertisesPositionSource = extendedFeatureFlags &
            RideBLEGeneratedProtocolV1.extendedPositionSourceMetadataFeature != 0
        guard advertisesPositionSource == (parsedPositionSource != nil) else {
            rejectDeviceCapabilities("Received inconsistent position source capabilities")
            return true
        }
        positionSourceMetadata = parsedPositionSource
        let advertisesDeviceLanguage = extendedFeatureFlags &
            RideBLEGeneratedProtocolV1.extendedDeviceLanguageV1Feature != 0
        guard advertisesDeviceLanguage == (parsedDeviceLanguage != nil) else {
            rejectDeviceCapabilities("Received inconsistent device language capabilities")
            return true
        }
        if supportsDeviceLanguage != advertisesDeviceLanguage {
            lastSentDeviceLanguage = nil
        }
        supportsDeviceLanguage = advertisesDeviceLanguage
        if let sent = lastSentDeviceLanguage, let record = parsedDeviceLanguage, record.holds(sent) {
            // Another capability refresh can cross the pending setting write.
            deviceLanguageRecord = record.applying(sent)
        } else {
            deviceLanguageRecord = parsedDeviceLanguage
        }
        navigationBatterySaving = parsedNavigationBatterySaving
        mapTheme = parsedMapTheme
        if parsedDisplay?.isEPaper == true { hardwareLabel = "Waveshare ePaper 3.97" }
        let legacyFlags = UInt8(truncatingIfNeeded: flags)
        let hasDeviceSounds = legacyFlags & DeviceBLEProtocol.deviceSoundsCapabilityMask != 0
        let hasPowerButtonHonk = hasDeviceSounds &&
            legacyFlags & DeviceBLEProtocol.powerButtonHonkCapabilityMask != 0
        let hasPowerButtonHonkAcknowledgement = hasPowerButtonHonk &&
            legacyFlags & DeviceBLEProtocol.powerButtonHonkAcknowledgementCapabilityMask != 0
        let hasIndependentMapProfiles =
            legacyFlags & DeviceBLEProtocol.independentMapProfilesCapabilityMask != 0
        let hasExtendedMapVisibility =
            legacyFlags & DeviceBLEProtocol.extendedMapVisibilityCapabilityMask != 0
        let hasBatteryStatusScreen =
            legacyFlags & DeviceBLEProtocol.batteryStatusScreenCapabilityMask != 0
        let hasDestinationPicker =
            legacyFlags & DeviceBLEProtocol.destinationPickerCapabilityMask != 0
        let hasWorkoutTelemetry =
            legacyFlags & DeviceBLEProtocol.workoutTelemetryCapabilityMask != 0
        let hasBirdsEyeMapNavigation =
            legacyExtendedFlags &
                DeviceBLEProtocol.birdsEyeMapNavigationExtendedCapabilityMask != 0 ||
            flags & DeviceBLEProtocol.birdsEyeMapNavigationCapabilityMask != 0
        let hasBirdsEyeMapNavigationPerspective =
            hasBirdsEyeMapNavigation &&
            (legacyExtendedFlags &
                DeviceBLEProtocol.birdsEyeMapNavigationPerspectiveExtendedCapabilityMask != 0 ||
             flags & DeviceBLEProtocol.birdsEyeMapNavigationPerspectiveCapabilityMask != 0)
        let hasBirdsEyeMapNavigationStrongerPerspective =
            hasBirdsEyeMapNavigationPerspective &&
            (legacyExtendedFlags &
                DeviceBLEProtocol.birdsEyeMapNavigationStrongerPerspectiveExtendedCapabilityMask != 0 ||
             flags & DeviceBLEProtocol.birdsEyeMapNavigationStrongerPerspectiveCapabilityMask != 0)
        let hasStreetLabels =
            flags & DeviceBLEProtocol.streetLabelsCapabilityMask != 0
        let has3DBuildings =
            flags & DeviceBLEProtocol.osm3DBuildingsCapabilityMask != 0
        let hasTopographicContours =
            flags & DeviceBLEProtocol.topographicContoursCapabilityMask != 0
        let hasMapPois =
            extendedFeatureFlags & DeviceBLEProtocol.mapPoisCapabilityMask != 0 &&
            hasExtendedMapVisibility && hasStreetLabels && has3DBuildings &&
            hasTopographicContours
        let hasRideAutomation =
            flags & DeviceBLEProtocol.rideAutomationCapabilityMask != 0
        let hasExplicitInvalidGPSHeading =
            flags & DeviceBLEProtocol.explicitInvalidGPSHeadingCapabilityMask != 0
        supportsGroupRiders = extendedFeatureFlags & RideBLEGeneratedProtocolV1.extendedGroupRidersV1Feature != 0
        supportsRouteElevation = extendedFeatureFlags &
            RideBLEGeneratedProtocolV1.extendedRouteElevationV1Feature != 0
        supportsRouteReferenceTrack = extendedFeatureFlags &
            RideBLEGeneratedProtocolV1.extendedRouteReferenceTrackV1Feature != 0
        let hasFriendMarkerScale = extendedFeatureFlags &
            RideBLEGeneratedProtocolV1.extendedFriendMarkerScaleV1Feature != 0
        if supportsFriendMarkerScale != hasFriendMarkerScale {
            hasSentFriendMarkerScaleForConnection = false
        }
        supportsFriendMarkerScale = hasFriendMarkerScale
        let hasScopedWatchController =
            flags & DeviceBLEProtocol.scopedWatchControllerCapabilityMask != 0
        let hasRemoteDeviceDebug =
            flags & DeviceBLEProtocol.remoteDeviceDebugCapabilityMask != 0
        let hasGPSPositionQualityV1 =
            flags & DeviceBLEProtocol.gpsPositionQualityV1CapabilityMask != 0
        let hasRendererDiagnostics =
            flags & DeviceBLEProtocol.rendererDiagnosticsCapabilityMask != 0
        let hasAutomaticDisplayOff =
            flags & DeviceBLEProtocol.automaticDisplayOffCapabilityMask != 0
        let hasDisplayInactivityTimeouts = hasAutomaticDisplayOff &&
            flags & DeviceBLEProtocol
                .displayInactivityTimeoutsCapabilityMask != 0
        let hasRideDiagnostics =
            flags & DeviceBLEProtocol.rideDiagnosticsCapabilityMask != 0
        let hasDetailedRideDiagnostics = hasRideDiagnostics &&
            flags & DeviceBLEProtocol.detailedRideDiagnosticsCapabilityMask != 0
        let hasRideDeliveryAcknowledgement =
            flags & DeviceBLEProtocol
                .rideDeliveryAcknowledgementCapabilityMask != 0
        let hasWorldRadio =
            flags & DeviceBLEProtocol.worldRadioCapabilityMask != 0
        let advertisesScreenConfiguration =
            flags & DeviceBLEProtocol.screenConfigurationCapabilityMask != 0
        guard !advertisesScreenConfiguration ||
                (prefix == DeviceBLEProtocol.deviceCapabilitiesV2Prefix &&
                 screenConfigurationCapabilities != nil) else {
            rejectDeviceCapabilities(
                "Received incomplete screen configuration capabilities"
            )
            return true
        }
        let hasWatchGPSMotionEvidenceV1 =
            flags & DeviceBLEProtocol
                .watchGPSMotionEvidenceV1CapabilityMask != 0
        if has3DBuildings && shouldApply3DBuildingVisibilityDefault {
            shouldApply3DBuildingVisibilityDefault = false
            UserDefaults.standard.set(
                true,
                forKey: SettingsKeys.mapPlusNavigationShowBuildings
            )
            UserDefaults.standard.set(
                false,
                forKey: SettingsKeys.mapPlusNavigationBuildingVisibilityDefaultPending
            )
            mapPlusNavigationShowBuildings = true
        }
        if let powerButtonConfig {
            guard hasPowerButtonHonk,
                  powerButtonConfig[0] <= 1,
                  let deviceSound = DeviceSound(rawValue: powerButtonConfig[1]),
                  powerButtonConfig[2] <= 100 else {
                rejectDeviceCapabilities("Received invalid device capabilities configuration")
                return true
            }
            if pendingPowerButtonHonkPacket == nil {
                let deviceHonkEnabled = powerButtonConfig[0] == 1
                isPowerButtonHonkEnabled = deviceHonkEnabled
                if deviceHonkEnabled {
                    selectedDeviceSound = DeviceSound.selectable(deviceSound)
                    deviceSoundVolumePercent = Double(powerButtonConfig[2])
                }
                saveSettings()
            } else {
                log("Ignored device capabilities configuration while a local update is pending")
            }
        }
        let shouldSynchronizePowerButtonHonk = hasPowerButtonHonk &&
            powerButtonConfig == nil &&
            (!hasReceivedDeviceCapabilities || !supportsPowerButtonHonk)
        let shouldResendMapProfilesForExtendedVisibility =
            hasReceivedDeviceCapabilities &&
            !supportsExtendedMapVisibility &&
            hasExtendedMapVisibility
        let shouldResendMapNavigationForBirdsEye =
            hasReceivedDeviceCapabilities &&
            ((!supportsBirdsEyeMapNavigation && hasBirdsEyeMapNavigation) ||
             (!supportsBirdsEyeMapNavigationPerspective &&
              hasBirdsEyeMapNavigationPerspective) ||
             (!supportsBirdsEyeMapNavigationStrongerPerspective &&
              hasBirdsEyeMapNavigationStrongerPerspective))
        if shouldResendMapProfilesForExtendedVisibility {
            hasSentMapProfileForConnection = false
            hasSentMapNavigationProfileForConnection = false
        } else if shouldResendMapNavigationForBirdsEye {
            hasSentMapNavigationProfileForConnection = false
        }
        if hasReceivedDeviceCapabilities && !supportsStreetLabels && hasStreetLabels {
            hasSentMapProfileForConnection = false
            hasSentMapNavigationProfileForConnection = false
        }
        if hasReceivedDeviceCapabilities && !supports3DBuildings && has3DBuildings {
            hasSentMapNavigationProfileForConnection = false
        }
        if hasReceivedDeviceCapabilities && !supportsMapPois && hasMapPois {
            hasSentMapProfileForConnection = false
            hasSentMapNavigationProfileForConnection = false
        }
        if hasReceivedDeviceCapabilities && !supportsMapNavigationOrientation &&
            flags & RideBLEGeneratedProtocolV1.mapNavigationOrientationFeature != 0 {
            hasSentMapNavigationProfileForConnection = false
        }
        if hasReceivedDeviceCapabilities &&
            supportsTopographicContours != hasTopographicContours {
            hasSentMapProfileForConnection = false
            hasSentMapNavigationProfileForConnection = false
        }
        if hasReceivedDeviceCapabilities &&
            (supportsBatteryStatusScreen != hasBatteryStatusScreen ||
             firmwareAdvertisesWorldRadio != hasWorldRadio) {
            hasSentScreenSettingsForConnection = false
        }
        if hasReceivedDeviceCapabilities &&
            supportsAutomaticDisplayOff != hasAutomaticDisplayOff {
            hasSentAutomaticDisplayOffForConnection = false
        }
        if hasReceivedDeviceCapabilities &&
            supportsDisplayInactivityTimeouts !=
                hasDisplayInactivityTimeouts {
            hasSentDisplayInactivityTimeoutsForConnection = false
        }
        supportsDeviceSounds = hasDeviceSounds
        supportsAutomaticDisplayOff = hasAutomaticDisplayOff
        supportsDisplayInactivityTimeouts = hasDisplayInactivityTimeouts
        supportsPowerButtonHonk = hasPowerButtonHonk
        supportsPowerButtonHonkAcknowledgement = hasPowerButtonHonkAcknowledgement
        supportsIndependentMapProfiles = hasIndependentMapProfiles
        supportsExtendedMapVisibility = hasExtendedMapVisibility
        supportsBirdsEyeMapNavigation = hasBirdsEyeMapNavigation
        supportsBirdsEyeMapNavigationPerspective = hasBirdsEyeMapNavigationPerspective
        supportsBirdsEyeMapNavigationStrongerPerspective =
            hasBirdsEyeMapNavigationStrongerPerspective
        supportsBatteryStatusScreen = hasBatteryStatusScreen
        supportsDestinationPicker = hasDestinationPicker
        supportsStreetLabels = hasStreetLabels
        supports3DBuildings = has3DBuildings
        supportsMapPois = hasMapPois
        supportsMapNavigationOrientation = flags &
            RideBLEGeneratedProtocolV1.mapNavigationOrientationFeature != 0
        supportsTerrainExperiments = flags & RideBLEGeneratedProtocolV1.terrainExperimentsFeature != 0
        supportsNavigation3DTerrain = supportsTerrainExperiments &&
            extendedFeatureFlags & RideBLEGeneratedProtocolV1.extendedNavigationTerrain3DFeature != 0
        supportsFineHillshade = supportsTerrainExperiments &&
            extendedFeatureFlags & RideBLEGeneratedProtocolV1.extendedFineHillshadeFeature != 0
        supportsTopographicContours = hasTopographicContours
        supportsRideAutomation = hasRideAutomation
        supportsExplicitInvalidGPSHeading = hasExplicitInvalidGPSHeading
        supportsScopedWatchController = hasScopedWatchController
        supportsRemoteDeviceDebug = hasRemoteDeviceDebug
        supportsGPSPositionQualityV1 = hasGPSPositionQualityV1
        supportsRendererDiagnostics = hasRendererDiagnostics
        supportsRendererBenchmarkSample = hasRendererDiagnostics &&
            flags & DeviceBLEProtocol.rendererBenchmarkSampleCapabilityMask != 0
        supportsRideDiagnostics = hasRideDiagnostics
        supportsDetailedRideDiagnostics = hasDetailedRideDiagnostics
        firmwareAdvertisesWorldRadio = hasWorldRadio
        if supportsRideDeliveryAcknowledgement &&
            !hasRideDeliveryAcknowledgement {
            cancelPendingRideApplicationDeliveries(notifyFailure: true)
        }
        supportsRideDeliveryAcknowledgement = hasRideDeliveryAcknowledgement
        // Treat a complete advertised contract as authoritative even if the
        // local characteristic is unexpectedly unavailable. Falling back to
        // legacy writes in that state would mutate the primary instances in
        // the device's new document. The controller instead fails closed when
        // its enqueue closure cannot reach the characteristic.
        supportsScreenConfiguration = advertisesScreenConfiguration
        // Activation selects configured instances on the same characteristic.
        supportsScreenActivation = advertisesScreenConfiguration &&
            extendedFeatureFlags &
                RideBLEGeneratedProtocolV1.extendedScreenActivationV1Feature != 0
        supportsClockScreen = advertisesScreenConfiguration &&
            screenConfigurationCapabilities?.supports(.clock) == true
        if advertisesScreenConfiguration,
           var capabilities = screenConfigurationCapabilities,
           let peripheral = connectedPeripheral,
           let deviceID = connectedDeviceID {
            capabilities.applyMapFeatures(extendedFeatureFlags)
            let maximumPlaintextWriteBytes = max(
                0,
                peripheral.maximumWriteValueLength(for: .withResponse) -
                    AuthenticatedBLEWriteSession.frameOverhead
            )
            deviceScreenConfigurationController.connect(
                deviceID: deviceID,
                generation: rideDeliveryConnectionGeneration,
                capabilities: capabilities,
                maximumPlaintextWriteBytes: maximumPlaintextWriteBytes,
                sendFrames: { [weak self] frames, sent, failed in
                    self?.enqueueScreenConfigurationFrames(
                        frames,
                        onSent: sent,
                        onWriteFailure: failed
                    ) ?? false
                }
            )
        } else {
            deviceScreenConfigurationController.markLegacyUnsupported()
        }
        supportsWatchGPSMotionEvidenceV1 = hasWatchGPSMotionEvidenceV1
        supportsWorkoutZonesV1 = hasWorkoutTelemetry && hasRideAutomation && hasRideDeliveryAcknowledgement
            && flags & RideBLEGeneratedProtocolV1.workoutZonesV1Feature != 0
            && workoutTelemetryCharacteristic != nil
            && (connectedPeripheral?.maximumWriteValueLength(for: .withResponse) ?? 0) >=
                WorkoutZoneDeviceCodecV1.maximumFrameBytes + AuthenticatedBLEWriteSession.frameOverhead
                    + RideBLEGeneratedProtocolV1.applicationCommandHeaderBytes
        if hasRideDiagnostics {
            sendDiagnosticsCaptureBindingIfNeeded()
        }
        if !hasRendererDiagnostics {
            rendererDiagnosticsChunks.reset()
            rendererDiagnosticsSnapshotJSON = nil
            rendererDiagnosticsStatus = "unsupported"
        } else if rendererDiagnosticsSnapshotJSON == nil {
            rendererDiagnosticsStatus = "ready"
        }
        updateWorkoutTelemetryCapability(hasWorkoutTelemetry)
        if !hasPowerButtonHonkAcknowledgement {
            clearPendingPowerButtonHonkConfiguration()
        }
        cancelCapabilityRecovery()
        capabilitiesAreProvisional = false
        hasReceivedDeviceCapabilities = true
        _ = reduceRideTransport(.capabilitiesAccepted(
            generation: rideTransportStateMachine.generation,
            schemaVersion: prefix == DeviceBLEProtocol.deviceCapabilitiesV2Prefix
                ? data[4]
                : 1
        ))
        receivedOwnerCapabilities(extendedFeatureFlags)
        retryPendingNavigationClear()
        if hasScopedWatchController,
           pendingWatchControllerOperation == nil {
            hasReceivedWatchControllerStatus = false
            enqueueAuthMessage("WCTRL_STATUS")
        } else if !hasScopedWatchController {
            watchControllerIDHex = nil
            hasReceivedWatchControllerStatus = false
        }
        log("Device capabilities: schema=\(prefix) flags=0x\(String(format: "%08X", flags)) legacyExtended=0x\(String(format: "%02X", legacyExtendedFlags))")
        sendScreenSettingsAfterCapabilityNegotiation()
        sendMapProfilesAfterCapabilityNegotiation()
        if shouldSynchronizePowerButtonHonk {
            // @Published updates in willSet. Defer until the support flag is
            // observable so the guarded send uses the negotiated capability.
            DispatchQueue.main.async { [weak self] in
                _ = self?.sendPowerButtonHonkConfiguration()
            }
        }
        return true
    }

    @discardableResult
    func sendSocialPacket(_ data: Data) -> Bool {
        guard supportsGroupRiders, isNavigationReady else { return false }
        return sendFallbackMapPacket(data, label: "group rider", writeClass: .settingsControl, atomically: true)
    }

    /// Largest plaintext ELV1 frame for this protected session, or nil when
    /// the device did not negotiate route elevation profiles.
    var routeElevationMaximumWriteLength: Int? {
        guard supportsRouteElevation, isNavigationReady,
              authenticatedWriteSession != nil,
              let endpoint = navigationWriteEndpoint else { return nil }
        return min(endpoint.maximumWriteLength, NavigationWriteQueue.maximumFrameBytes)
    }

    /// Largest plaintext RTK1 frame for this protected session, or nil when
    /// the device draws only the compatible single detour line.
    var routeReferenceTrackMaximumWriteLength: Int? {
        guard supportsRouteReferenceTrack, isNavigationReady,
              authenticatedWriteSession != nil,
              let endpoint = navigationWriteEndpoint else { return nil }
        return min(endpoint.maximumWriteLength, NavigationWriteQueue.maximumFrameBytes)
    }

    /// Queues one RTK1 frame (set or clear) on the protected navigation
    /// channel. Replaceable state: a newer frame replaces a pending one.
    @discardableResult
    func sendRouteReferenceTrack(_ frame: Data) -> Bool {
        guard let maximumLength = routeReferenceTrackMaximumWriteLength,
              let endpoint = navigationWriteEndpoint,
              frame.count <= maximumLength,
              frame.starts(with: Data(RideBLEGeneratedProtocolV1.routeReferenceTrackMagic.utf8)),
              !firmwareMaintenanceActive,
              !firmwareMaintenanceReconnectExpected else {
            return false
        }
        guard enqueueNavigationWrite(
            frame,
            endpoint: endpoint,
            label: "route reference track",
            writeClass: .route,
            coalescingKey: DeviceBLEProtocol.routeReferenceTrackCoalescingKey
        ) else {
            log("Route reference track not queued: write queue unavailable")
            return false
        }
        return true
    }

    /// Queues one logical ELV1 message on the protected navigation channel: a
    /// STATE frame or a complete BEGIN/CHUNK/COMMIT transfer, never a prefix.
    /// A single coalescible frame (progress) replaces an older pending one.
    @discardableResult
    func sendRouteElevationFrames(_ frames: [Data], coalescible: Bool) -> Bool {
        guard let maximumLength = routeElevationMaximumWriteLength,
              let endpoint = navigationWriteEndpoint,
              !frames.isEmpty,
              frames.allSatisfy({ $0.count <= maximumLength }),
              !firmwareMaintenanceActive,
              !firmwareMaintenanceReconnectExpected else {
            return false
        }
        if coalescible, frames.count == 1 {
            return enqueueNavigationWrite(
                frames[0],
                endpoint: endpoint,
                label: "route elevation progress",
                writeClass: .rideControl,
                coalescingKey: DeviceBLEProtocol.routeElevationProgressCoalescingKey
            )
        }
        let writes = frames.enumerated().map { index, frame in
            NavigationWrite(
                data: frame,
                label: "route elevation \(index + 1)/\(frames.count)",
                writeClass: .rideControl
            )
        }
        guard navigationWriteQueue.enqueueAtomically(writes) else {
            log("Route elevation frames not queued: insufficient write queue capacity")
            return false
        }
        flushPendingNavigationWrites(endpoint: endpoint)
        scheduleNavigationFlushRetryIfNeeded()
        return true
    }

    @discardableResult
    func handleNavigationCharacteristicNotification(_ data: Data) -> Bool {
        if data.starts(with: Data("GACK".utf8)) {
            if isNavigationReady && supportsGroupRiders && data.count == 17 { onSocialAcknowledgement?(data) }
            return true
        }
        if data.starts(with: Data(RideBLEGeneratedProtocolV1.routeElevationAcknowledgementMagic.utf8)) {
            if isNavigationReady && supportsRouteElevation &&
                data.count == DeviceBLEProtocol.routeElevationAcknowledgementBytes {
                onRouteElevationAcknowledgement?(data)
            }
            return true
        }
        if data.starts(with: RideBLEApplicationAcknowledgementV1.prefix) {
            guard supportsRideDeliveryAcknowledgement,
                  let acknowledgement =
                    RideBLEApplicationAcknowledgementV1.decode(data) else {
                recoverFromRideApplicationFailure(
                    "malformed application acknowledgement"
                )
                return true
            }
            handleRideApplicationAcknowledgement(acknowledgement)
            return true
        }
        let ridePrefix = Data(DeviceBLEProtocol.rideAutomationFallbackPrefix.utf8)
        if data.starts(with: ridePrefix) {
            guard isNavigationReady,
                  supportsRideAutomation,
                  let frame = RideAutomationFrame(
                    Data(data.dropFirst(ridePrefix.count))
                  ) else {
                log("Rejected invalid ride automation fallback")
                return true
            }
            onRideAutomationFrame?(frame)
            return true
        }
        if data.starts(with: Data(DeviceBLEProtocol.worldRadioRequestPrefix.utf8)) {
            // Consume, so no later parser sees it. The app does not stream radio.
            log("Ignored World Radio request; the app no longer offers World Radio")
            return true
        }
        if DeviceWorkoutStartRequest.matches(data) {
            guard isConnected, isNavigationReady else {
                log("Ignored workout start request before authentication completed")
                return true
            }
            log("Received workout start request")
            onWorkoutStartRequest?()
            return true
        }
        if let request = DeviceDestinationRequest.parse(data) {
            guard isConnected, isNavigationReady else {
                log("Ignored destination request before authentication completed")
                return true
            }
            log("Received destination request generation=\(request.generation) token=\(request.token)")
            onDestinationRequest?(request)
            return true
        }
        if handlePowerButtonHonkStatusNotification(data) {
            return true
        }
        if handleDeviceCapabilitiesNotification(data) {
            return true
        }
        if handleRendererDiagnosticsNotification(data) {
            return true
        }
        if handleDeviceTransferStatusNotification(data) {
            return true
        }
        return handleMapTransferStatusNotification(data)
    }

    private func handleRideApplicationAcknowledgement(
        _ acknowledgement: RideBLEApplicationAcknowledgementV1
    ) {
        guard let pending = pendingRideApplicationDeliveries[
            acknowledgement.commandID
        ] else {
            // A duplicated or delayed acknowledgement may arrive after the
            // logical command completed. Protected notification sequencing and
            // the command ID make it safe to ignore.
            return
        }
        guard pending.connectionGeneration == rideDeliveryConnectionGeneration else {
            return
        }
        let disposition = RideBLEApplicationAcknowledgementPolicyV1.disposition(
            pending: .init(
                commandType: pending.commandType,
                commandID: pending.commandID,
                stateGeneration: pending.stateGeneration
            ),
            acknowledgement: acknowledgement
        )
        switch disposition {
        case .ignored:
            return
        case .invalidLeaseGeneration:
            finishRideApplicationDelivery(
                commandID: acknowledgement.commandID,
                outcome: .transportFailure(
                    reason: "invalid lease generation in application acknowledgement",
                    failureReason: .applicationRejected
                )
            )
            return
        case .completed(let result):
            let ackStartedAt = pending.physicallyCompletedAtUptime ??
                pending.admittedAtUptime
            let acknowledgementLatencyMs = max(
                0,
                Int(((ProcessInfo.processInfo.systemUptime - ackStartedAt) *
                    1_000).rounded())
            )
            // CoreBluetooth write callbacks do not include a write identity.
            // Keep an outstanding ATT slot occupied until its own callback (or
            // watchdog) arrives so a delayed callback cannot complete a later
            // write. The application ACK still completes the logical command.
            let isAwaitingATTCallback =
                pendingATTWrite?.applicationCommandID ==
                    acknowledgement.commandID
            finishRideApplicationDelivery(
                commandID: acknowledgement.commandID,
                outcome: .acknowledged
            )
            diagnosticsRecorder?.record(
                category: .ble,
                event: "ride_command_acknowledged",
                fields: [
                    "commandClass": String(
                        acknowledgement.commandType.rawValue
                    ),
                    "result": String(result.rawValue),
                    "latencyMs": String(acknowledgementLatencyMs),
                    "retries": String(pending.retryCount),
                    "outcome": isAwaitingATTCallback
                        ? "application_ack_att_pending"
                        : "application_ack_complete",
                ]
            )
            if !isAwaitingATTCallback,
               let endpoint = navigationWriteEndpoint {
                flushPendingNavigationWrites(endpoint: endpoint)
                scheduleNavigationFlushRetryIfNeeded()
            }
        case .rejected(let result):
            finishRideApplicationDelivery(
                commandID: acknowledgement.commandID,
                outcome: .transportFailure(
                    reason: "firmware rejected critical state result=\(result.rawValue)",
                    failureReason: .applicationRejected
                )
            )
        }
    }

    @discardableResult
    func handleRendererDiagnosticsNotification(_ data: Data) -> Bool {
        guard data.count >= 4,
              let prefix = String(data: data.prefix(4), encoding: .utf8) else {
            return false
        }
        if prefix == DeviceBLEProtocol.rendererMetricsChunkPrefix {
            guard supportsRendererDiagnostics else {
                rendererDiagnosticsChunks.reset()
                rendererDiagnosticsStatus = "unsupported"
                return true
            }
            guard let result = rendererDiagnosticsChunks.consume(data) else {
                return false
            }
            switch result {
            case .pending:
                rendererDiagnosticsStatus = "receiving"
            case let .complete(body):
                applyRendererDiagnosticsBody(body)
            case .rejected:
                rendererDiagnosticsStatus = "invalid snapshot"
            }
            return true
        }
        guard prefix == DeviceBLEProtocol.rendererMetricsResponsePrefix else {
            return false
        }
        guard supportsRendererDiagnostics else {
            rendererDiagnosticsChunks.reset()
            rendererDiagnosticsStatus = "unsupported"
            return true
        }
        rendererDiagnosticsChunks.reset()
        applyRendererDiagnosticsBody(Data(data.dropFirst(4)))
        return true
    }

    private func applyRendererDiagnosticsBody(_ body: Data) {
        guard supportsRendererDiagnostics,
              let json = RendererDiagnosticsSnapshotEnvelope
                .normalizedJSONString(body) else {
            rendererDiagnosticsStatus = "invalid snapshot"
            log("Received invalid renderer diagnostics snapshot")
            return
        }
        rendererDiagnosticsSnapshotJSON = json
        rendererDiagnosticsRevision &+= 1
        rendererDiagnosticsStatus = "snapshot received"
        log("Renderer diagnostics snapshot received: \(body.count) bytes")
    }

    @discardableResult
    func handlePowerButtonHonkStatusNotification(_ data: Data) -> Bool {
        guard data.count >= 4,
              String(data: data.prefix(4), encoding: .utf8) ==
                DeviceBLEProtocol.powerButtonHonkStatusPrefix else {
            return false
        }

        let appliedIndex: Int
        let configStartIndex: Int
        var acknowledgedPacket = Data(DeviceBLEProtocol.powerButtonHonkPrefix.utf8)
        switch data.count {
        case 8:
            appliedIndex = 4
            configStartIndex = 5
        case 12:
            acknowledgedPacket.append(data.subdata(in: 4..<8))
            appliedIndex = 8
            configStartIndex = 9
        default:
            log("Received invalid PWR honk apply status")
            return true
        }

        guard data[appliedIndex] <= 1,
              data[configStartIndex] <= 1,
              DeviceSound(rawValue: data[configStartIndex + 1]) != nil,
              data[configStartIndex + 2] <= 100 else {
            log("Received invalid PWR honk apply status")
            return true
        }

        acknowledgedPacket.append(
            data.subdata(in: configStartIndex..<(configStartIndex + 3))
        )
        guard acknowledgedPacket == pendingPowerButtonHonkPacket else {
            log("Ignored stale PWR honk apply status")
            return true
        }

        if data[appliedIndex] == 1 {
            log("PWR honk configuration acknowledged")
            powerButtonHonkConfigurationError = nil
            clearPendingPowerButtonHonkConfiguration()
        } else {
            log("Device rejected PWR honk configuration; retrying")
            schedulePowerButtonHonkRetry(
                for: acknowledgedPacket,
                after: powerButtonHonkFailureRetryDelay
            )
        }
        return true
    }

    @discardableResult
    func handleDeviceTransferStatusNotification(_ data: Data) -> Bool {
        guard data.count >= 4,
              let prefix = String(data: data.prefix(4), encoding: .utf8) else {
            return false
        }

        if prefix == DeviceBLEProtocol.deviceTransferStatusChunkPrefix {
            return handleDeviceTransferStatusChunk(data)
        }
        if prefix == DeviceBLEProtocol.deviceTransferSessionReadyPrefix {
            applyDeviceTransferSessionReady(Data(data.dropFirst(4)))
            return true
        }
        guard prefix == DeviceBLEProtocol.deviceTransferStatusPrefix else {
            return false
        }

        return applyDeviceTransferStatusBody(Data(data.dropFirst(4)))
    }

    /// The compact message leaves out everything but the session itself. A
    /// full status follows it and remains the only source of the rest.
    private func applyDeviceTransferSessionReady(_ body: Data) {
        guard let ready = DeviceTransferSessionReadyMessage(body: body) else {
            log("Ignored an unreadable device transfer session message")
            return
        }
        // Chunks composed before the session was ready describe older state.
        deviceTransferStatusChunkTransferID = nil
        deviceTransferStatusChunkCount = 0
        deviceTransferStatusChunks.removeAll(keepingCapacity: true)
        deviceTransferMode = "map"
        deviceTransferBaseURL = ready.baseURL
        deviceTransferAccessPointSSID = ready.accessPointSSID
        deviceTransferAccessPointPassphrase = ready.accessPointPassphrase
        deviceTransferNetworkTransport = ready.networkTransport
        deviceTransferNetworkSSID = ready.accessPointSSID
        deviceTransferUsedHotspotFallback = false
        deviceTransferHotspotFallbackReason = nil
        deviceTransferSessionToken = ready.sessionToken
        deviceTransferGeneration = ready.transferGeneration
        deviceTransferTLSIdentityVersion = ready.tlsIdentityVersion
        deviceTransferTLSCertificateSHA256 = ready.tlsCertificateSHA256
        supportsSecureDeviceTransferV1 = ready.secureTransferV1
        supportsSignedMapStreamV1 = ready.signedMapStreamV1
        deviceTransferLegacyArchivePolicy =
            ready.legacyArchiveDisabled ? "disabled" : nil
        deviceTransferSessionReadyRevision &+= 1
        log("Device transfer session is ready")
    }

    private func handleDeviceTransferStatusChunk(_ data: Data) -> Bool {
        guard data.count >= 7 else {
            firmwareUpdateStatus = "invalid status"
            return true
        }
        let transferID = data[4]
        let index = data[5]
        let count = data[6]
        guard count > 0, index < count else {
            firmwareUpdateStatus = "invalid status"
            return true
        }
        if deviceTransferStatusChunkTransferID != transferID ||
            deviceTransferStatusChunkCount != count {
            deviceTransferStatusChunkTransferID = transferID
            deviceTransferStatusChunkCount = count
            deviceTransferStatusChunks.removeAll(keepingCapacity: true)
        }
        deviceTransferStatusChunks[index] = Data(data.dropFirst(7))
        guard deviceTransferStatusChunks.count == Int(count) else {
            return true
        }
        var body = Data()
        for chunkIndex in UInt8(0)..<count {
            guard let chunk = deviceTransferStatusChunks[chunkIndex] else {
                return true
            }
            body.append(chunk)
        }
        deviceTransferStatusChunkTransferID = nil
        deviceTransferStatusChunkCount = 0
        deviceTransferStatusChunks.removeAll(keepingCapacity: true)
        return applyDeviceTransferStatusBody(body)
    }

    private func applyDeviceTransferStatusBody(_ body: Data) -> Bool {

        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            firmwareUpdateStatus = "invalid status"
            log("Received invalid device transfer status payload")
            return true
        }

        if let live = object["diagnosticsLive"] as? [String: Any],
           let validated = DeviceDiagnosticsTransferManager.validatedLiveTail(live) {
            diagnosticsLiveTail = validated
        }
        if let policy = object["diagnosticsPolicy"],
           let data = try? JSONSerialization.data(withJSONObject: policy),
           let decoded = try? JSONDecoder().decode(DiagnosticsCaptureStatus.self, from: data),
           decoded.valid {
            diagnosticsCaptureStatus = decoded
        } else {
            diagnosticsCaptureStatus = nil
        diagnosticsLiveTail = nil
        }
        let enabled = object["enabled"] as? Bool ?? false
        deviceTransferMode = object["mode"] as? String ?? ""
        if let baseURLString = object["baseUrl"] as? String {
            deviceTransferBaseURL = URL(string: baseURLString)
        } else {
            deviceTransferBaseURL = nil
        }
        deviceTransferAccessPointSSID = object["apSsid"] as? String
        deviceTransferAccessPointPassphrase = object["apPassphrase"] as? String
        deviceTransferNetworkTransport = object["networkTransport"] as? String
        deviceTransferNetworkSSID = object["networkSsid"] as? String
        deviceTransferUsedHotspotFallback =
            object["hotspotFallback"] as? Bool ?? false
        deviceTransferHotspotFallbackReason =
            object["hotspotFallbackReason"] as? String
        deviceTransferSessionToken = object["sessionToken"] as? String
        deviceTransferGeneration =
            (object["transferGeneration"] as? NSNumber)?.uint32Value ?? 0
        deviceTransferRemoteStatusRevision =
            (object["statusRevision"] as? NSNumber)?.uint32Value ?? 0
        if let tls = object["tls"] as? [String: Any] {
            deviceTransferTLSIdentityVersion =
                (tls["identityVersion"] as? NSNumber)?.uint32Value ?? 0
            deviceTransferTLSCertificateSHA256 =
                tls["certificateSha256"] as? String
        } else {
            deviceTransferTLSIdentityVersion = 0
            deviceTransferTLSCertificateSHA256 = nil
        }
        if let pendingTLS = object["pendingTls"] as? [String: Any] {
            deviceTransferPendingTLSIdentityVersion =
                (pendingTLS["identityVersion"] as? NSNumber)?.uint32Value ?? 0
            deviceTransferPendingTLSCertificateSHA256 =
                pendingTLS["certificateSha256"] as? String
        } else {
            deviceTransferPendingTLSIdentityVersion = 0
            deviceTransferPendingTLSCertificateSHA256 = nil
        }
        if let capabilities = object["capabilities"] as? [String: Any] {
            supportsSecureDeviceTransferV1 =
                capabilities["secureTransferV1"] as? Bool ?? false
            supportsSignedMapStreamV1 =
                capabilities["signedMapStreamV1"] as? Bool ?? false
            supportsMapOperationsV1 =
                capabilities["mapOperationsV1"] as? Bool ?? false
            supportsFirmwareMaintenanceV1 =
                capabilities["firmwareMaintenanceV1"] as? Bool ?? false
            deviceTransferLegacyArchivePolicy =
                capabilities["legacyArchivePolicy"] as? String
        } else {
            supportsSecureDeviceTransferV1 = false
            supportsSignedMapStreamV1 = false
            supportsMapOperationsV1 = false
            supportsFirmwareMaintenanceV1 = false
            deviceTransferLegacyArchivePolicy = nil
        }
        if let lastError = object["lastError"] as? [String: Any] {
            deviceTransferLastErrorCode = lastError["code"] as? String
            deviceTransferLastErrorMessage = lastError["message"] as? String
            deviceTransferLastErrorSequence =
                (lastError["sequence"] as? NSNumber)?.uint64Value
        } else {
            deviceTransferLastErrorCode = nil
            deviceTransferLastErrorMessage = nil
            deviceTransferLastErrorSequence = nil
        }
        if let failure = object["wifiStartFailure"] as? [String: Any],
           let step = failure["step"] as? String,
           let before = failure["before"] as? [String: Any],
           let after = failure["after"] as? [String: Any] {
            func memory(_ values: [String: Any]) -> DeviceTransferWiFiStartFailure.Memory {
                DeviceTransferWiFiStartFailure.Memory(
                    internalFree: (values["internalFree"] as? NSNumber)?.uint32Value ?? 0,
                    internalLargest: (values["internalLargest"] as? NSNumber)?.uint32Value ?? 0,
                    dmaFree: (values["dmaFree"] as? NSNumber)?.uint32Value ?? 0,
                    dmaLargest: (values["dmaLargest"] as? NSNumber)?.uint32Value ?? 0
                )
            }
            deviceTransferWiFiStartFailure = DeviceTransferWiFiStartFailure(
                step: step,
                espError: (failure["espError"] as? NSNumber)?.int32Value ?? 0,
                before: memory(before), after: memory(after)
            )
        } else {
            // Older firmware has no classified Wi-Fi startup telemetry.
            deviceTransferWiFiStartFailure = nil
        }
#if DEBUG
        if let code = deviceTransferLastErrorCode, !code.isEmpty {
            // Firmware limits this authenticated status field to non-secret
            // failure classification and memory telemetry. Transfer tokens,
            // hotspot credentials, and TLS identity material are never part
            // of the retained error message.
            let message = deviceTransferLastErrorMessage
                .flatMap { $0.isEmpty ? nil : $0 }
            log("Device transfer error: \(message.map { "\(code): \($0)" } ?? code)")
        }
        if let failure = object["firstTransferFailure"] as? [String: Any] {
            let generation = (failure["generation"] as? NSNumber)?.uint32Value ?? 0
            let atMs = (failure["atMs"] as? NSNumber)?.uint32Value ?? 0
            let key = "\(generation):\(atMs)"
            if key != lastLoggedTransferFailureKey {
                lastLoggedTransferFailureKey = key
                let reason = failure["reason"] as? String ?? "unknown"
                let branch = failure["fileAbortBranch"] as? String ?? "none"
                let numericKeys = [
                    "headerBytes", "bodyBytes", "inputBytes", "offsetBytes",
                    "attemptedBytes", "elapsedSinceProgressMs", "rawTlsResult",
                    "immediateErrno", "firstFatalTlsResult", "firstFatalErrno",
                    "pollResult", "pollFlags", "tlsWriteCalls", "wantReadCalls",
                    "wantWriteCalls", "rawZeroCalls", "fatalWriteCalls",
                    "positivePartialCalls", "lastWriteDurationUs", "fileRequested",
                    "fileReturned", "fileErrno", "authorizationBits",
                ]
                let values = numericKeys.compactMap { field -> String? in
                    guard let value = failure[field] as? NSNumber else { return nil }
                    return "\(field)=\(value)"
                }
                let booleanKeys = ["firstFatalSeen", "fileError", "fileEof"]
                let booleanValues = booleanKeys.compactMap { field -> String? in
                    guard let value = failure[field] as? Bool else { return nil }
                    return "\(field)=\(value)"
                }
                let memory = failure["memory"] as? [String: Any] ?? [:]
                let memoryKeys = ["internalFree", "internalLargest", "dmaFree",
                                  "dmaLargest", "psramFree", "psramLargest"]
                let memoryValues = memoryKeys.compactMap { field -> String? in
                    guard let value = memory[field] as? NSNumber else { return nil }
                    return "\(field)=\(value)"
                }
                log("Device transfer first failure: reason=\(reason) branch=\(branch) "
                    + (values + booleanValues + memoryValues).joined(separator: " "))
            }
        }
#endif
        if let storage = object["storage"] as? [String: Any] {
            deviceStorageBackend = storage["backend"] as? String
            deviceStoragePowerCycleRequired =
                storage["powerCycleRequired"] as? Bool
        } else {
            // Optional for compatibility with firmware released before the
            // native-SDMMC migration protocol extension.
            deviceStorageBackend = nil
            deviceStoragePowerCycleRequired = nil
        }
        if let positionSource = object["positionSource"] as? [String: Any],
           let status = DevicePositionSourceStatus(json: positionSource) {
            devicePositionSourceStatus = status
            devicePositionSourceStatusReceivedAt = Date()
        } else {
            // Optional: firmware before the position-source report omits it.
            devicePositionSourceStatus = nil
            devicePositionSourceStatusReceivedAt = nil
        }
        if let resources = object["resources"] as? [String: Any] {
            deviceTransferResourceSnapshot = DeviceTransferResourceSnapshot(
                internalFree: (resources["internalFree"] as? NSNumber)?.uint32Value ?? 0,
                internalLargest: (resources["internalLargest"] as? NSNumber)?.uint32Value ?? 0,
                dmaFree: (resources["dmaFree"] as? NSNumber)?.uint32Value ?? 0,
                dmaLargest: (resources["dmaLargest"] as? NSNumber)?.uint32Value ?? 0,
                psramFree: (resources["psramFree"] as? NSNumber)?.uint32Value ?? 0,
                psramLargest: (resources["psramLargest"] as? NSNumber)?.uint32Value ?? 0,
                minimumInternalFree: (resources["minimumInternalFree"] as? NSNumber)?.uint32Value ?? 0,
                minimumInternalLargest: (resources["minimumInternalLargest"] as? NSNumber)?.uint32Value ?? 0,
                minimumDmaFree: (resources["minimumDmaFree"] as? NSNumber)?.uint32Value ?? 0,
                minimumDmaLargest: (resources["minimumDmaLargest"] as? NSNumber)?.uint32Value ?? 0,
                minimumPsramFree: (resources["minimumPsramFree"] as? NSNumber)?.uint32Value ?? 0,
                minimumPsramLargest: (resources["minimumPsramLargest"] as? NSNumber)?.uint32Value ?? 0,
                workerStackHighWaterBytes: (resources["workerStackHighWaterBytes"] as? NSNumber)?.uint32Value ?? 0,
                internalOwnerStackHighWaterBytes: (resources["internalOwnerStackHighWaterBytes"] as? NSNumber)?.uint32Value ?? 0,
                phase: resources["phase"] as? String ?? "unknown"
            )
        } else {
            deviceTransferResourceSnapshot = nil
        }
        if let maintenance = object["maintenance"] as? [String: Any] {
            firmwareMaintenanceActive =
                maintenance["active"] as? Bool ?? false
            firmwareMaintenanceStage =
                maintenance["stage"] as? String ?? "normal"
            firmwareMaintenanceCorrelation =
                (maintenance["correlation"] as? NSNumber)?.uint32Value ?? 0
            if firmwareMaintenanceActive {
                for writeClass in NavigationWriteClass.allCases
                    where writeClass != .transfer {
                    navigationWriteQueue.removePendingWrites(
                        ofClass: writeClass
                    )
                }
            }
        } else {
            firmwareMaintenanceActive = false
            firmwareMaintenanceStage = "normal"
            firmwareMaintenanceCorrelation = 0
        }
        firmwareOperation = (object["firmwareOperation"] as? [String: Any]).flatMap { value in
            guard let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
            return try? JSONDecoder().decode(FirmwareOperationReceipt.self, from: data)
        }
        if let checkpoint = object["bootCheckpoint"] as? [String: Any] {
            firmwareBootSequence =
                (checkpoint["bootSequence"] as? NSNumber)?.uint32Value
            firmwareBootFingerprint =
                (checkpoint["bootFingerprint"] as? NSNumber)?.uint32Value
            firmwareBootNormalReady =
                checkpoint["normalReady"] as? Bool ?? false
            firmwareBootMaintenance =
                checkpoint["maintenance"] as? Bool ?? false
            firmwareBuildProfile = checkpoint["profile"] as? String
            firmwareOTAState = checkpoint["otaState"] as? String
        } else {
            firmwareBootSequence = nil
            firmwareBootFingerprint = nil
            firmwareBootNormalReady = false
            firmwareBootMaintenance = false
        }
        // A fresh status revision must never inherit OTA authorization
        // or layout from a previous packet that included firmware details.
        let firmware = object["firmware"] as? [String: Any]
        firmwareOTAEligible = firmware?["otaEligible"] as? Bool
        firmwareOTAEligibilityCode = firmware?["eligibilityCode"] as? String
        firmwareInactivePartition = firmware?["inactivePartition"] as? String
        firmwareMaximumImageBytes = firmware?["maxImageBytes"] as? Int
        firmwareRunningPartition = firmware?["runningPartition"] as? String
        deviceTransferStatusRevision &+= 1

        if let firmware {
            firmwareUpdateStatus = firmware["status"] as? String ?? (enabled ? "unknown" : "idle")
            firmwareBuildProfile =
                firmware["profile"] as? String ?? firmwareBuildProfile
            firmwareOTAState =
                firmware["otaState"] as? String ?? firmwareOTAState
            firmwareTarget = firmware["target"] as? String ?? firmwareTarget
            firmwareVersion = firmware["version"] as? String ?? firmwareVersion
            firmwareBuild = firmware["build"] as? Int ?? firmwareBuild
            firmwareGitSha = firmware["gitSha"] as? String ?? firmwareGitSha
            firmwareUpdateReceivedBytes = firmware["receivedBytes"] as? Int ?? 0
            firmwareUpdateTotalBytes = firmware["totalBytes"] as? Int ?? 0
            firmwareFlashOwnerStackHighWaterBytes =
                (firmware["flashOwnerStackHighWaterBytes"] as? NSNumber)?.uint32Value
            if let lastError = firmware["lastError"] as? [String: Any] {
                let code = lastError["code"] as? String ?? "error"
                let message = lastError["message"] as? String ?? ""
                firmwareUpdateLastError = message.isEmpty ? code : "\(code): \(message)"
            } else {
                firmwareUpdateLastError = nil
            }
        }

        let modeDescription = deviceTransferMode.isEmpty ? "none" : deviceTransferMode
        if let resources = deviceTransferResourceSnapshot {
            let flashStack = firmwareFlashOwnerStackHighWaterBytes
                .map(String.init) ?? "unknown"
            log(
                "Device transfer resources: phase=\(resources.phase) " +
                "correlation=\(firmwareMaintenanceCorrelation) " +
                "build=\(firmwareBuild) git=\(firmwareGitSha) " +
                "internal=\(resources.internalFree)/\(resources.minimumInternalFree) " +
                "dma=\(resources.dmaFree)/\(resources.minimumDmaFree) " +
                "psram=\(resources.psramFree)/\(resources.minimumPsramFree) " +
                "workerStack=\(resources.workerStackHighWaterBytes) " +
                "internalOwnerStack=\(resources.internalOwnerStackHighWaterBytes) " +
                "flashOwnerStack=\(flashStack)"
            )
        }
        if let code = deviceTransferLastErrorCode {
            let sequence = deviceTransferLastErrorSequence.map(String.init) ?? "unknown"
            let message = deviceTransferLastErrorMessage ?? "none"
            log(
                "Device transfer status: \(modeDescription) " +
                "lastError=\(code) sequence=\(sequence) message=\(message)"
            )
        } else {
            log("Device transfer status: \(modeDescription)")
        }
        return true
    }

    @discardableResult
    func handleMapTransferStatusNotification(_ data: Data) -> Bool {
        guard data.count >= 4,
              let prefix = String(data: data.prefix(4), encoding: .utf8) else {
            return false
        }
        if prefix == DeviceBLEProtocol.mapTransferStatusChunkPrefix {
            return handleMapTransferStatusChunk(data)
        }
        guard prefix == DeviceBLEProtocol.mapTransferStatusPrefix else { return false }
        return applyMapTransferStatusBody(Data(data.dropFirst(4)))
    }

    private func handleMapTransferStatusChunk(_ data: Data) -> Bool {
        guard data.count >= 7 else {
            mapTransferStatusDescription = "invalid status"
            return true
        }
        let transferID = data[4]
        let index = data[5]
        let count = data[6]
        guard count > 0, index < count else {
            mapTransferStatusDescription = "invalid status"
            return true
        }
        if mapTransferStatusChunkTransferID != transferID ||
            mapTransferStatusChunkCount != count {
            mapTransferStatusChunkTransferID = transferID
            mapTransferStatusChunkCount = count
            mapTransferStatusChunks.removeAll(keepingCapacity: true)
        }
        mapTransferStatusChunks[index] = Data(data.dropFirst(7))
        guard mapTransferStatusChunks.count == Int(count) else { return true }

        var body = Data()
        for chunkIndex in UInt8(0)..<count {
            guard let chunk = mapTransferStatusChunks[chunkIndex] else { return true }
            body.append(chunk)
        }
        mapTransferStatusChunkTransferID = nil
        mapTransferStatusChunkCount = 0
        mapTransferStatusChunks.removeAll(keepingCapacity: true)
        return applyMapTransferStatusBody(body)
    }

    private func hideProvisionalActiveMap() {
        // Firmware selects the pointer before the renderer acknowledges it. Keep a
        // different previous selection visible, but never advertise the candidate
        // (including a failed candidate) as an installed Saved Map.
        guard let activeDeviceMap,
              MapActivationVisibilityPolicy.hidesActiveSelection(
                activeMapID: activeDeviceMap.mapID,
                activeSessionID: activeDeviceMap.sessionID,
                activationStatus: mapTransferActivationStatus,
                activationMapID: mapTransferActivationMapId,
                activationSessionID: mapTransferActivationSessionId) else { return }
        self.activeDeviceMap = nil
    }

    private func projectMapSelectionHealth(_ health: MapSelectionHealth?, fieldPresent: Bool,
                                           activeRoot: String?) {
        if fieldPresent || mapSelectionHealthProjection.hasObservedHealth {
            guard isConnected, let connectedDeviceID, !connectedDeviceID.isEmpty,
                  activeDeviceID == nil || activeDeviceID == connectedDeviceID,
                  mapSelectionHealthDeviceID == nil || mapSelectionHealthDeviceID == connectedDeviceID,
                  mapSelectionHealthConnectionEpoch == nil || mapSelectionHealthConnectionEpoch == transferConnectionEpoch else {
                activeDeviceMap = nil
                return
            }
            mapSelectionHealthDeviceID = connectedDeviceID
            mapSelectionHealthConnectionEpoch = transferConnectionEpoch
        }
        let visible = mapSelectionHealthProjection.apply(health, fieldPresent: fieldPresent,
            activeRoot: activeRoot, mapID: mapTransferActiveMapId,
            sessionID: mapTransferActiveSessionId)
        mapSelectionHealth = mapSelectionHealthProjection.health
        let awaitingTerminalReceipt = health.map { selection in
            !selection.operationID.isEmpty && mapOperationStatus?.operationID == selection.operationID &&
                mapOperationStatus?.phase != "installed"
        } ?? false
        if !visible || awaitingTerminalReceipt { activeDeviceMap = nil }
    }

    func captureMapTransferHTTPStatusContext() -> MapTransferHTTPStatusContext? {
        guard isConnected, let connectedDeviceID, !connectedDeviceID.isEmpty,
              let token = deviceTransferSessionToken, !token.isEmpty else { return nil }
        return MapTransferHTTPStatusContext(deviceID: connectedDeviceID, selectedDeviceID: activeDeviceID,
            connectionEpoch: transferConnectionEpoch, transferGeneration: deviceTransferGeneration,
            authorizationDigest: SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined())
    }

    func isCurrentMapTransferHTTPStatusContext(_ context: MapTransferHTTPStatusContext?) -> Bool {
        guard let context else { return false }
        return captureMapTransferHTTPStatusContext() == context
    }

    @discardableResult
    func applyAuthenticatedMapTransferStatus(_ status: MapTransferDeviceStatus,
                                             context: MapTransferHTTPStatusContext) -> Bool {
        guard isCurrentMapTransferHTTPStatusContext(context) else { return false }
        applyVerifiedMapTransferStatus(status)
        return true
    }

#if HOST_TESTING
    // Fixture injection only. Production HTTP projections require captured context.
    func applyAuthenticatedMapTransferStatus(_ status: MapTransferDeviceStatus) {
        applyVerifiedMapTransferStatus(status)
    }
#endif

    private func projectDeviceMapLibrary(_ page: DeviceMapLibrary?) {
        guard let page else {
            deviceMapLibrary = nil; deviceMapLibraryPages = DeviceMapLibraryPages(); return
        }
        let result = deviceMapLibraryPages.ingest(page)
        deviceMapLibrary = result.library
        if let offset = result.nextOffset,
           isNavigationReady, authenticatedWriteSession != nil,
           !firmwareMaintenanceReconnectExpected,
           let packet = MapLibraryControlPacket.page(offset: offset) {
            _ = sendTransferControlPacket(packet, label: "device map library page",
                coalescingKey: "transfer.map.library.page")
        }
    }

    private func applyVerifiedMapTransferStatus(_ status: MapTransferDeviceStatus) {
        if status.hasMapLibrary || status.mapLibrary != nil { supportsDeviceMapLibrary = true }
        projectDeviceMapLibrary(status.mapLibrary)
        if let enabled = status.enabled {
            mapTransferModeEnabled = enabled
        }
        mapTransferActiveMapId = status.activeMapId ?? ""
        mapTransferActiveSessionId = status.activeSessionId ?? ""
        activeMapManifestReceipt = status.activeManifestReceipt ?? ""
        mapTransferStreamTrust = status.streamTrust
        // Only firmware that publishes the renderer-layer block (POI profile
        // fields with runtime font/POI health) may replace the BLE-reported
        // renderer state. Older HTTP status reports font health as merely
        // "format >= 2", so keep the BLE projection exactly as before.
        if status.poiProfileVersion != nil {
            activeMapRendererFormat = status.activeRendererFormat
            activeMapLabelProfileVersion = status.labelProfileVersion
            activeMapLabelLanguages = status.labelLanguages ?? []
            activeMapFontAssetHealthy = status.fontAssetHealthy ?? false
            activeMapPoiProfileVersion = status.poiProfileVersion
            activeMapPoiIndexProfileVersion = status.poiIndexProfileVersion
            activeMapPoiDataHealthy = status.poiDataHealthy ?? false
            activeMapPoiIndexHealthy = status.poiIndexHealthy ?? false
            activeMapContourLayerIncluded = status.contourLayerIncluded ?? false
        }
        normalizeActiveMapPoiStatus()
        if let mapID = status.activeMapId {
            activeDeviceMap = DeviceActiveMapDescriptor(
                mapID: mapID,
                sessionID: status.activeSessionId,
                manifestReceipt: status.activeManifestReceipt,
                displayName: status.activeMapDisplayName,
                boundsE7: status.activeMapBoundsE7
            )
        } else {
            activeDeviceMap = nil
        }

        if let activation = status.activation {
            mapTransferActivationOwnerRecoveryCode = activation.ownerRecoveryCode
            mapTransferActivationTerminalCode = activation.terminalCode
            mapTransferActivationStatus = activation.status ?? "idle"
            mapTransferActivationSequence = activation.sequence
            mapTransferActivationSessionId = activation.sessionId ?? ""
            mapTransferActivationMapId = activation.mapId ?? ""
            mapTransferActivationStep = activation.step
            mapTransferActivationStepCount = activation.steps
            mapTransferActivationProgress = activation.progress
            if let error = activation.error {
                let code = error.code ?? "activation_error"
                let message = error.message ?? ""
                mapTransferActivationError = message.isEmpty
                    ? code
                    : "\(code): \(message)"
            } else {
                mapTransferActivationError = nil
            }
        } else {
            mapTransferActivationStatus = "idle"
            mapTransferActivationSequence = nil
            mapTransferActivationSessionId = ""
            mapTransferActivationMapId = ""
            mapTransferActivationStep = nil
            mapTransferActivationStepCount = nil
            mapTransferActivationProgress = nil
            mapTransferActivationError = nil
            mapTransferActivationOwnerRecoveryCode = nil
            mapTransferActivationTerminalCode = nil
        }
        projectMapSelectionHealth(status.selectionHealth, fieldPresent: status.selectionHealth != nil,
                                  activeRoot: status.activeRoot)
        hideProvisionalActiveMap()
        mapTransferBootID = status.selectionHealth.map(\.bootID).flatMap {
            MapOperationQueryPacket.make(operationID: $0) != nil ? $0 : nil
        }
        hasFreshMapTransferStatus = true
    }

    private func normalizeActiveMapPoiStatus() {
        guard !mapTransferActiveMapId.isEmpty,
              activeMapRendererFormat == 5,
              activeMapPoiProfileVersion == 1,
              activeMapPoiIndexProfileVersion == 1 else {
            activeMapPoiProfileVersion = nil
            activeMapPoiIndexProfileVersion = nil
            activeMapPoiDataHealthy = false
            activeMapPoiIndexHealthy = false
            activeMapContourLayerIncluded = false
            return
        }
    }

    private func applyMapTransferStatusBody(_ body: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            mapTransferStatusDescription = "invalid status"
            log("Received invalid map transfer status payload")
            return true
        }

        if let operation = object["operation"] as? [String: Any] {
            mapOperationStatus = nil
            if let data = try? JSONSerialization.data(withJSONObject: operation),
               let receipt = try? JSONDecoder().decode(DeviceMapOperationReceipt.self, from: data),
               receipt.schemaVersion == 1,
               MapOperationQueryPacket.make(operationID: receipt.operationID) != nil {
                mapOperationStatus = receipt
                mapOperationConnectionEpoch = transferConnectionEpoch
                mapOperationObservationGeneration &+= 1
            }
        }

        mapTransferModeEnabled = object["enabled"] as? Bool ?? false
        if let baseURLString = object["baseUrl"] as? String {
            mapTransferBaseURL = URL(string: baseURLString)
        } else {
            mapTransferBaseURL = nil
        }
        mapTransferAccessPointSSID = object["apSsid"] as? String
        mapTransferActiveMapId = object["activeMapId"] as? String ?? ""
        mapTransferActiveSessionId = object["activeSessionId"] as? String ?? ""
        activeMapManifestReceipt = object["activeManifestReceipt"] as? String ?? ""
        mapTransferStreamTrust = object["streamTrust"] as? [String]
        activeDeviceMap = DeviceActiveMapDescriptor(statusObject: object)
        if let library = object["mapLibrary"],
           let data = try? JSONSerialization.data(withJSONObject: library),
           let decoded = try? JSONDecoder().decode(DeviceMapLibrary.self, from: data), decoded.isValid {
            projectDeviceMapLibrary(decoded)
        } else {
            projectDeviceMapLibrary(nil)
        }
        activeMapRendererFormat =
            (object["activeRendererFormat"] as? NSNumber)?.intValue
        activeMapLabelProfileVersion =
            (object["labelProfileVersion"] as? NSNumber)?.intValue
        activeMapLabelLanguages = object["labelLanguages"] as? [String] ?? []
        activeMapFontAssetHealthy = object["fontAssetHealthy"] as? Bool ?? false
        activeMapPoiProfileVersion =
            (object["poiProfileVersion"] as? NSNumber)?.intValue
        activeMapPoiIndexProfileVersion =
            (object["poiIndexProfileVersion"] as? NSNumber)?.intValue
        activeMapPoiDataHealthy = object["poiDataHealthy"] as? Bool ?? false
        activeMapPoiIndexHealthy = object["poiIndexHealthy"] as? Bool ?? false
        activeMapContourLayerIncluded = object["contourLayerIncluded"] as? Bool ?? false
        activeMapTopographyProfileVersion =
            (object["topographyProfileVersion"] as? NSNumber)?.intValue
        activeMapTopographySectionHealthy =
            object["topographySectionHealthy"] as? Bool ?? false
        activeMapTopographyQualityMode =
            object["topographyQualityMode"] as? String ?? ""
        activeMapContourMinorIntervalM =
            (object["contourMinorIntervalM"] as? NSNumber)?.intValue
        activeMapContourIndexIntervalM =
            (object["contourIndexIntervalM"] as? NSNumber)?.intValue
        activeMapContourNoDataMillionths =
            (object["contourNoDataMillionths"] as? NSNumber)?.intValue
        activeMapContainsContours = object["containsContours"] as? Bool ?? false
        activeMapTopographySourcePolicyReceiptPrefix =
            object["topographySourcePolicyReceiptPrefix"] as? String ?? ""
        if let activation = object["activation"] as? [String: Any] {
            mapTransferActivationOwnerRecoveryCode = activation["ownerRecoveryCode"] as? String
            mapTransferActivationTerminalCode = activation["terminalCode"] as? String
            mapTransferActivationStatus = activation["status"] as? String ?? "idle"
            mapTransferActivationSequence =
                (activation["sequence"] as? NSNumber)?.uint32Value
            mapTransferActivationSessionId = activation["sessionId"] as? String ?? ""
            mapTransferActivationMapId = activation["mapId"] as? String ?? ""
            mapTransferActivationStep = (activation["step"] as? NSNumber)?.intValue
            mapTransferActivationStepCount = (activation["steps"] as? NSNumber)?.intValue
            mapTransferActivationProgress = (activation["progress"] as? NSNumber)?.intValue
            if let activationError = activation["error"] as? [String: Any] {
                let code = activationError["code"] as? String ?? "activation_error"
                let message = activationError["message"] as? String ?? ""
                mapTransferActivationError = message.isEmpty ? code : "\(code): \(message)"
            } else {
                mapTransferActivationError = nil
            }
        } else {
            mapTransferActivationStatus = "idle"
            mapTransferActivationSequence = nil
            mapTransferActivationSessionId = ""
            mapTransferActivationMapId = ""
            mapTransferActivationStep = nil
            mapTransferActivationStepCount = nil
            mapTransferActivationProgress = nil
            mapTransferActivationError = nil
            mapTransferActivationOwnerRecoveryCode = nil
            mapTransferActivationTerminalCode = nil
        }
        normalizeActiveMapPoiStatus()
        deviceHasSDCard = object["sdPresent"] as? Bool
        deviceMapStateKnown = object["mapStateKnown"] as? Bool ?? false
        deviceMapFoundForCurrentLocation = object["mapFound"] as? Bool
        deviceMapBlockCount = object["mapBlocks"] as? Int ?? 0

        if let lastError = object["lastError"] as? [String: Any] {
            let code = lastError["code"] as? String ?? "error"
            let message = lastError["message"] as? String ?? ""
            mapTransferLastError = message.isEmpty ? code : "\(code): \(message)"
        } else if let activeError = object["activeError"] as? [String: Any],
                  (activeError["code"] as? String) != "active_missing" {
            let code = activeError["code"] as? String ?? "active_error"
            let message = activeError["message"] as? String ?? ""
            mapTransferLastError = message.isEmpty ? code : "\(code): \(message)"
        } else {
            mapTransferLastError = nil
        }

        if mapTransferModeEnabled, let mapTransferBaseURL {
            mapTransferStatusDescription = mapTransferBaseURL.absoluteString
        } else {
            mapTransferStatusDescription = "transfer mode disabled"
        }

        let health = (object["selectionHealth"] as? [String: Any]).flatMap {
            try? JSONSerialization.data(withJSONObject: $0)
        }.flatMap { try? JSONDecoder().decode(MapSelectionHealth.self, from: $0) }
        mapTransferBootID = health.map(\.bootID).flatMap {
            MapOperationQueryPacket.make(operationID: $0) != nil ? $0 : nil
        }
        projectMapSelectionHealth(health, fieldPresent: object["selectionHealth"] != nil,
                                  activeRoot: object["activeRoot"] as? String)
        hideProvisionalActiveMap()
        hasFreshMapTransferStatus = true
        log("Map transfer status: \(mapTransferStatusDescription)")
        return true
    }
    
    func peripheral(_ peripheral: CBPeripheral, 
                   didReadRSSI RSSI: NSNumber, 
                   error: Error?) {
        guard BLELocalForgetPolicy.acceptsCallback(
            peripheralIdentifier: peripheral.identifier,
            currentIdentifier: connectedPeripheral?.identifier,
            forgottenIdentifiers: locallyForgottenPeripheralIdentifiers
        ) else {
            return
        }
        if error == nil {
            signalStrength = RSSI.intValue
        }
    }
}

private extension DateFormatter {
    static let bleDebugTimestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

// MARK: - Helper Extension

extension BLEManager {
    
    /// Read RSSI periodically to monitor connection strength
    func startMonitoringRSSI() {
        rssiTimer?.invalidate()
        rssiTimer = Timer.scheduledOnMainActor(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, let peripheral = self.connectedPeripheral, self.isConnected else {
                return
            }
            peripheral.readRSSI()
        }
    }
}

extension BLEManager: RideAutomationBLETransport {
    var rideAutomationSupportPublisher: AnyPublisher<Bool, Never> {
        $supportsRideAutomation.combineLatest($rideTransportPhase, $watchLeadsRide)
            .map { supported, phase, yielded in supported && phase == .ready && !yielded }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var rideAutomationDevicePublisher: AnyPublisher<String?, Never> {
        $connectedDeviceID.eraseToAnyPublisher()
    }
}
