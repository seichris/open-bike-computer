import Foundation
import CoreBluetooth
import CryptoKit
import Security

struct KnownBikeComputerDevice: Codable, Equatable, Identifiable {
    let deviceID: String
    var peripheralIdentifier: UUID
    var name: String
    var lastConnectedAt: Date
    var isLegacy: Bool

    var id: String { deviceID }

    var shortIdentifier: String {
        guard !isLegacy, deviceID.count >= 8 else {
            return String(peripheralIdentifier.uuidString.prefix(4)).uppercased()
        }
        return String(deviceID.suffix(4)).uppercased()
    }
}

struct DiscoveredBikeComputerDevice: Equatable, Identifiable {
    let peripheralIdentifier: UUID
    var advertisedName: String
    var shortIdentifier: String
    var identitySuffix: String?
    var isClaimed: Bool?
    var rssi: Int
    var lastSeenAt: Date

    var id: UUID { peripheralIdentifier }

    var registrationDescription: String {
        switch isClaimed {
        case .some(true): return String(localized: "Registered")
        case .some(false): return String(localized: "Not registered")
        case nil: return String(localized: "Registration unknown")
        }
    }

    static func parse(
        peripheralIdentifier: UUID,
        localName: String?,
        manufacturerData: Data?,
        rssi: Int,
        now: Date = Date()
    ) -> DiscoveredBikeComputerDevice {
        var shortIdentifier = String(peripheralIdentifier.uuidString.prefix(4)).uppercased()
        var identitySuffix: String?
        var isClaimed: Bool?
        if let data = manufacturerData,
           data.count == DeviceOwnershipProtocol.advertisementLength,
           data[0] == 0xFF,
           data[1] == 0xFF,
           data[2] == DeviceOwnershipProtocol.version {
            isClaimed = data[3] & DeviceOwnershipProtocol.claimedFlag != 0
            let parsedIdentitySuffix = data.subdata(in: 4..<8).ownershipHex.uppercased()
            identitySuffix = parsedIdentitySuffix
            shortIdentifier = String(parsedIdentitySuffix.suffix(4))
        }
        let advertisedName: String
        if let localName = localName.nilIfEmpty {
            // A registered Bicino advertises the name its owner gave it, and
            // that name is shown exactly as it is.
            advertisedName = isClaimed == true
                ? localName
                : DeviceOwnershipProtocol.unregisteredDeviceDisplayName(localName)
        } else {
            advertisedName =
                "\(DeviceOwnershipProtocol.unregisteredDeviceName) \(shortIdentifier.suffix(4))"
        }
        return DiscoveredBikeComputerDevice(
            peripheralIdentifier: peripheralIdentifier,
            advertisedName: advertisedName,
            shortIdentifier: shortIdentifier,
            identitySuffix: identitySuffix,
            isClaimed: isClaimed,
            rssi: rssi,
            lastSeenAt: now
        )
    }
}

struct BikeComputerPairingPrompt: Equatable, Identifiable {
    let peripheralIdentifier: UUID
    let deviceName: String
    let shortIdentifier: String
    let comparisonCode: Int
    let isReplacingExistingRegistration: Bool

    var id: UUID { peripheralIdentifier }
    var formattedCode: String { String(format: "%06d", comparisonCode) }
}

enum DeviceOwnershipProtocol {
    static let version: UInt8 = 2
    static let advertisementLength = 8
    static let claimedFlag: UInt8 = 1
    static let ownerIDLength = 16
    static let deviceIDLength = 16
    static let ownerKeyLength = 32
    static let publicKeyLength = 65
    static let maximumNameBytes = 24
    static let defaultDeviceName = "My Bicino"
    /// A Bicino without an owner advertises this word and the last four
    /// digits of its device ID, for example "Bicino 158D".
    static let unregisteredDeviceName = "Bicino"
    /// Earlier firmware used this word in the same place.
    static let earlierUnregisteredDeviceName = "BikeComputer"

    /// The name to show for a Bicino without an owner, whichever firmware it
    /// runs: the earlier default name becomes today's, and any other name is
    /// returned as it is.
    static func unregisteredDeviceDisplayName(_ advertisedName: String) -> String {
        guard advertisedName.hasPrefix(earlierUnregisteredDeviceName) else {
            return advertisedName
        }
        let suffix = advertisedName.dropFirst(earlierUnregisteredDeviceName.count)
        if suffix.isEmpty { return unregisteredDeviceName }
        let digits = suffix.dropFirst()
        guard suffix.first == " ",
              digits.count == 4,
              digits.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isLowercase }) else {
            return advertisedName
        }
        return unregisteredDeviceName + suffix
    }

    static func normalizedName(_ proposedName: String) -> String {
        let trimmed = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultDeviceName }
        var result = ""
        for character in trimmed {
            let characterText = String(character)
            let bytes = characterText.utf8
            guard !bytes.contains(where: { $0 == 0 || $0 == 0x7C || $0 < 0x20 || $0 == 0x7F }) else {
                continue
            }
            let candidate = result + characterText
            guard candidate.utf8.count <= maximumNameBytes else { break }
            result = candidate
        }
        return result.isEmpty ? defaultDeviceName : result
    }

    static func resolvedName(
        reportedName: String,
        existingName: String?,
        peripheralName: String?
    ) -> String {
        if !reportedName.isEmpty { return normalizedName(reportedName) }
        if let existingName, !existingName.isEmpty {
            return normalizedName(existingName)
        }
        if let peripheralName, !peripheralName.isEmpty {
            return normalizedName(peripheralName)
        }
        return defaultDeviceName
    }

    static func resolvedInfoName(
        reportedName: String,
        isClaimed: Bool,
        existingName: String?,
        peripheralName: String?
    ) -> String {
        resolvedName(
            reportedName: isClaimed && existingName != nil ? "" : reportedName,
            existingName: existingName,
            peripheralName: peripheralName
        )
    }
}

enum DeviceOwnershipFlowPolicy {
    static func allowsLegacyFallback(
        knownDevice: KnownBikeComputerDevice?,
        pairingCandidate: DiscoveredBikeComputerDevice?
    ) -> Bool {
        guard pairingCandidate?.isClaimed == nil else { return false }
        return knownDevice?.isLegacy == true
    }
}

enum BLEDiscoveryFreshnessPolicy {
    static let maximumAge: TimeInterval = 6

    static func retained(
        _ devices: [DiscoveredBikeComputerDevice],
        now: Date = Date(),
        maximumAge: TimeInterval = maximumAge
    ) -> [DiscoveredBikeComputerDevice] {
        devices.filter { now.timeIntervalSince($0.lastSeenAt) <= maximumAge }
    }
}

enum BLEDiscoverySignalPolicy {
    static func rank(for rssi: Int) -> Int {
        // Core Bluetooth reserves 127 for an unavailable RSSI measurement.
        rssi == 127 ? Int.min : rssi
    }

    static func description(for rssi: Int) -> String {
        rssi == 127 ? String(localized: "Unavailable") : String(localized: "\(rssi) dBm")
    }
}

enum BLEExplicitDiscoveryPolicy {
    // Keep visible rows in discovery order while the user chooses a board.
    // Only automatic discovery ranks candidates by signal strength.
    static func merge(
        _ candidate: DiscoveredBikeComputerDevice,
        into devices: inout [DiscoveredBikeComputerDevice]
    ) {
        if let index = devices.firstIndex(where: { $0.id == candidate.id }) {
            devices[index] = candidate
        } else {
            devices.append(candidate)
        }
    }

    static func selection(
        for row: DiscoveredBikeComputerDevice,
        in devices: [DiscoveredBikeComputerDevice],
        now: Date = Date()
    ) -> DiscoveredBikeComputerDevice? {
        BLEDiscoveryFreshnessPolicy.retained(devices, now: now).first {
            $0.id == row.id && $0.identitySuffix == row.identitySuffix
        }
    }
}

enum BLEScanPurpose: Equatable {
    case none
    case trustedReconnect(UUID)
    case opportunisticDiscovery
    case explicitDiscovery
    case selectedPeripheral(UUID)

    var discoversUnknownDevices: Bool {
        self == .opportunisticDiscovery || self == .explicitDiscovery
    }

    var allowsDuplicateAdvertisements: Bool {
        discoversUnknownDevices
    }

    var logDescription: String {
        switch self {
        case .none: return "none"
        case .trustedReconnect: return "trusted reconnect"
        case .opportunisticDiscovery: return "opportunistic discovery"
        case .explicitDiscovery: return "explicit discovery"
        case .selectedPeripheral: return "selected peripheral"
        }
    }
}

enum BLEScanCallbackDrainPolicy {
    static let interval: TimeInterval = 0.1

    static func delay(
        after lastPhysicalStop: Date?,
        now: Date = Date()
    ) -> TimeInterval {
        guard let lastPhysicalStop else { return 0 }
        return max(0, interval - now.timeIntervalSince(lastPhysicalStop))
    }
}

struct BLEUnknownScanObservationGate {
    private(set) var activeGeneration: UInt64?
    private var identifiersSeenOnce: Set<UUID> = []

    mutating func begin(generation: UInt64) {
        activeGeneration = generation
        identifiersSeenOnce.removeAll()
    }

    mutating func end() {
        activeGeneration = nil
        identifiersSeenOnce.removeAll()
    }

    mutating func acceptsRepeatedObservation(
        peripheralIdentifier: UUID,
        generation: UInt64
    ) -> Bool {
        guard activeGeneration == generation else { return false }
        return !identifiersSeenOnce.insert(peripheralIdentifier).inserted
    }
}

enum BLEDiscoveryOrigin: Equatable {
    case opportunistic
    case explicit
}

struct BLEScanContext: Equatable {
    let isApplicationActive: Bool
    let isBluetoothPoweredOn: Bool
    let hasActiveBLESession: Bool
    let knownDeviceCount: Int
    let trustedPeripheralIdentifier: UUID?
    let shouldReconnectTrustedPeripheral: Bool
    let explicitDiscoveryRequested: Bool
    let selectedPeripheralIdentifier: UUID?
    let isUnknownDiscoverySuppressed: Bool
    let isExclusiveOperationActive: Bool
}

enum BLEScanLifecyclePolicy {
    static func purpose(for context: BLEScanContext) -> BLEScanPurpose {
        guard context.isBluetoothPoweredOn,
              !context.hasActiveBLESession,
              !context.isExclusiveOperationActive else {
            return .none
        }

        if context.isApplicationActive,
           let selected = context.selectedPeripheralIdentifier {
            return .selectedPeripheral(selected)
        }
        if context.isApplicationActive,
           context.explicitDiscoveryRequested {
            return .explicitDiscovery
        }
        if context.shouldReconnectTrustedPeripheral,
           let trusted = context.trustedPeripheralIdentifier {
            return .trustedReconnect(trusted)
        }
        if context.isApplicationActive,
           context.knownDeviceCount == 0,
           !context.isUnknownDiscoverySuppressed {
            return .opportunisticDiscovery
        }
        return .none
    }
}

struct BLEDiscoveryObservation: Equatable {
    let device: DiscoveredBikeComputerDevice
    let generation: UInt64
}

enum BLEOpportunisticCandidatePolicy {
    static func isEligible(
        _ observation: BLEDiscoveryObservation,
        activeGeneration: UInt64?,
        knownDevices: [KnownBikeComputerDevice],
        serviceMatched: Bool,
        now: Date = Date()
    ) -> Bool {
        guard serviceMatched,
              observation.generation == activeGeneration,
              knownDevices.isEmpty,
              observation.device.isClaimed == false,
              observation.device.identitySuffix != nil,
              now.timeIntervalSince(observation.device.lastSeenAt) <=
                BLEDiscoveryFreshnessPolicy.maximumAge else {
            return false
        }

        let observedSuffix = observation.device.identitySuffix?.uppercased()
        return !knownDevices.contains { known in
            if known.peripheralIdentifier == observation.device.peripheralIdentifier {
                return true
            }
            guard !known.isLegacy,
                  let observedSuffix else { return false }
            return known.deviceID.uppercased().hasSuffix(observedSuffix)
        }
    }

    static func strongest(
        from observations: [BLEDiscoveryObservation],
        activeGeneration: UInt64?,
        knownDevices: [KnownBikeComputerDevice],
        now: Date = Date()
    ) -> BLEDiscoveryObservation? {
        observations
            .filter {
                isEligible(
                    $0,
                    activeGeneration: activeGeneration,
                    knownDevices: knownDevices,
                    serviceMatched: true,
                    now: now
                )
            }
            .sorted {
                let lhsRank = BLEDiscoverySignalPolicy.rank(
                    for: $0.device.rssi
                )
                let rhsRank = BLEDiscoverySignalPolicy.rank(
                    for: $1.device.rssi
                )
                if lhsRank != rhsRank {
                    return lhsRank > rhsRank
                }
                return $0.device.peripheralIdentifier.uuidString <
                    $1.device.peripheralIdentifier.uuidString
            }
            .first
    }
}

enum BLEExplicitDiscoveryStartAction: Equatable {
    case start
    case confirmDisconnect
    case cancelConnection
}

enum BLEExplicitDiscoveryStartPolicy {
    static func action(
        hasActiveBLESession: Bool,
        isConnecting: Bool
    ) -> BLEExplicitDiscoveryStartAction {
        if isConnecting { return .cancelConnection }
        return hasActiveBLESession ? .confirmDisconnect : .start
    }
}

enum NearbyBicinoSetupStage: Equatable {
    case offer
    case pairing

    mutating func advanceToPairing() {
        self = .pairing
    }
}

enum NearbyBicinoCandidateEndReason: Equatable {
    case dismissed
    case expiredBeforePresentation
}

enum NearbyBicinoCandidateLifecyclePolicy {
    static func suppressesFurtherDiscovery(
        after reason: NearbyBicinoCandidateEndReason
    ) -> Bool {
        reason == .dismissed
    }
}

enum BikeComputerPairingErrorAction: Equatable {
    case retry
    case close
}

enum BikeComputerPairingErrorActionPolicy {
    static func action(
        hasRetainedNearbyCandidate: Bool
    ) -> BikeComputerPairingErrorAction {
        hasRetainedNearbyCandidate ? .close : .retry
    }
}

enum NearbyBicinoPresentationPolicy {
    static func shouldPresent(
        isApplicationActive: Bool,
        knownDeviceCount: Int,
        hasActiveBLESession: Bool,
        hasBlockingPresentation: Bool,
        isMapAreaSelectionActive: Bool,
        isSuppressed: Bool
    ) -> Bool {
        isApplicationActive &&
            knownDeviceCount == 0 &&
            !hasActiveBLESession &&
            !hasBlockingPresentation &&
            !isMapAreaSelectionActive &&
            !isSuppressed
    }

    static func routeID(peripheralIdentifier: UUID) -> String {
        "nearby-bicino:\(peripheralIdentifier.uuidString.lowercased())"
    }

    static func shouldRetainCandidateDuringConnection(
        discoveryOrigin: BLEDiscoveryOrigin?,
        hasPendingPairingSession: Bool
    ) -> Bool {
        discoveryOrigin == .opportunistic && hasPendingPairingSession
    }
}

enum BikeComputersMenuPolicy {
    static func title(knownDeviceCount: Int) -> String {
        switch knownDeviceCount {
        case 0:
            return String(localized: "Connect your Bicino")
        case 1:
            return String(localized: "Bicino & Bike Sensors")
        default:
            return String(localized: "Bicino & Bike Sensors")
        }
    }

    static func shouldStartDiscoveryOnEntry(knownDeviceCount: Int) -> Bool {
        knownDeviceCount == 0
    }

    static func shouldShowConnectNewDeviceAction(knownDeviceCount: Int) -> Bool {
        knownDeviceCount > 0
    }

    static func shouldResumeOwnedDiscovery(
        ownsDiscoveryLifecycle: Bool,
        isBluetoothPoweredOn: Bool,
        isExplicitDiscoveryActive: Bool,
        pairingCompletedDuringPresentation: Bool
    ) -> Bool {
        ownsDiscoveryLifecycle && isBluetoothPoweredOn &&
            !isExplicitDiscoveryActive && !pairingCompletedDuringPresentation
    }

    static func shouldRestartOwnedDiscoveryOnForeground(
        isApplicationActive: Bool,
        ownsDiscoveryLifecycle: Bool,
        hasPresentedCandidate: Bool,
        isSensorEnrollmentActive: Bool
    ) -> Bool {
        isApplicationActive && ownsDiscoveryLifecycle &&
            !hasPresentedCandidate && !isSensorEnrollmentActive
    }
}

enum BikeComputerSettingsDiscoveryCommand: Equatable {
    case suspendUnknownDiscovery
    case resumeUnknownDiscovery
    case beginExplicitDiscovery
    case cancelOwnedDiscovery
}

struct BikeComputerSettingsDiscoveryTransition: Equatable {
    let ownsDiscoveryLifecycle: Bool
    let commands: [BikeComputerSettingsDiscoveryCommand]
}

enum BikeComputerSettingsDiscoveryLifecyclePolicy {
    static func sensorEnrollmentChanged(
        isLooking: Bool,
        shouldStartDiscovery: Bool,
        ownsDiscoveryLifecycle: Bool
    ) -> BikeComputerSettingsDiscoveryTransition {
        if isLooking {
            return BikeComputerSettingsDiscoveryTransition(
                ownsDiscoveryLifecycle: ownsDiscoveryLifecycle,
                commands: [.suspendUnknownDiscovery]
            )
        }
        if shouldStartDiscovery && !ownsDiscoveryLifecycle {
            return BikeComputerSettingsDiscoveryTransition(
                ownsDiscoveryLifecycle: true,
                commands: [
                    .resumeUnknownDiscovery,
                    .beginExplicitDiscovery
                ]
            )
        }
        return BikeComputerSettingsDiscoveryTransition(
            ownsDiscoveryLifecycle: ownsDiscoveryLifecycle,
            commands: [.resumeUnknownDiscovery]
        )
    }

    static func screenDisappeared(
        ownsDiscoveryLifecycle: Bool
    ) -> BikeComputerSettingsDiscoveryTransition {
        BikeComputerSettingsDiscoveryTransition(
            ownsDiscoveryLifecycle: false,
            commands: ownsDiscoveryLifecycle
                ? [.cancelOwnedDiscovery, .resumeUnknownDiscovery]
                : [.resumeUnknownDiscovery]
        )
    }
}

enum BikeComputerSettingsPresentationPolicy {
    static func settingsLinkTitle(knownDeviceCount: Int) -> String {
        if knownDeviceCount == 0 {
            return String(localized: "Connect your Bicino!")
        }
        return String(localized: "Bicino & Bike Sensors")
    }

    static func shouldPromoteSettingsLink(knownDeviceCount: Int) -> Bool {
        knownDeviceCount == 0
    }

    static func shouldShowDeviceScreens(knownDeviceCount: Int) -> Bool {
        knownDeviceCount > 0
    }

    /// Brightness, power, screen and sound settings sit at the bottom of
    /// Bicino & Bike Sensors once a Bicino is known; first-time setup stays
    /// focused on finding one.
    static func shouldShowHardwareSettings(knownDeviceCount: Int) -> Bool {
        knownDeviceCount > 0
    }

    static func shouldShowSensorManagement(
        hasEverConnectedBikeComputer: Bool,
        sensorProfileCount: Int,
        isExplicitSensorSetup: Bool = false
    ) -> Bool {
        isExplicitSensorSetup || hasEverConnectedBikeComputer ||
            sensorProfileCount > 0
    }

    static func title(
        knownDeviceCount: Int,
        isExplicitBikeComputerSetup: Bool
    ) -> String {
        if isExplicitBikeComputerSetup {
            return BikeComputersMenuPolicy.title(
                knownDeviceCount: knownDeviceCount
            )
        }
        if knownDeviceCount == 0 {
            return String(localized: "Connect your Bicino")
        }
        return String(localized: "Bicino & Bike Sensors")
    }

    static func shouldStartDiscovery(
        knownDeviceCount: Int,
        isExplicitBikeComputerSetup: Bool,
        isSensorLooking: Bool,
        hasSensorCandidates: Bool
    ) -> Bool {
        isExplicitBikeComputerSetup
            && BikeComputersMenuPolicy.shouldStartDiscoveryOnEntry(
                knownDeviceCount: knownDeviceCount
            )
            && !isSensorLooking
            && !hasSensorCandidates
    }

    static func shouldShowConnectAction(
        knownDeviceCount: Int,
        isExplicitBikeComputerSetup: Bool
    ) -> Bool {
        !isExplicitBikeComputerSetup
            || BikeComputersMenuPolicy.shouldShowConnectNewDeviceAction(
                knownDeviceCount: knownDeviceCount
            )
    }

    static func shouldShowExplicitDiscoveryState(
        scanPurpose: BLEScanPurpose
    ) -> Bool {
        scanPurpose == .explicitDiscovery
    }

    static func shouldShowConnectAction(
        baseEligibility: Bool,
        scanPurpose: BLEScanPurpose,
        isExplicitDiscoveryPending: Bool = false
    ) -> Bool {
        baseEligibility && scanPurpose != .explicitDiscovery &&
            !isExplicitDiscoveryPending
    }
}

nonisolated enum BikeComputerOnboardingPreferencePolicy {
    static func prefersIPhoneOnly(
        storedPreference: Bool,
        knownDeviceCount: Int
    ) -> Bool {
        storedPreference && knownDeviceCount == 0
    }
}

enum BLEPendingScanPolicy {
    static let timeout: TimeInterval = 8

    static func accepts(
        discoveredIdentifier: UUID,
        pendingIdentifier: UUID
    ) -> Bool {
        discoveredIdentifier == pendingIdentifier
    }
}

enum BLEPairingCancellationPolicy {
    static func shouldDisconnect(
        connectedPeripheralIdentifier: UUID?,
        pairingPeripheralIdentifier: UUID?,
        hasActivePairing: Bool
    ) -> Bool {
        hasActivePairing && connectedPeripheralIdentifier != nil &&
            connectedPeripheralIdentifier == pairingPeripheralIdentifier
    }
}

enum BLEOwnershipLifecyclePhase: Equatable {
    case idle
    case discovering
    case pairing(UUID)
    case comparisonReady(UUID)
    case submitting(UUID)
}

struct BLEOwnershipCancellation: Equatable {
    let pairingPeripheralIdentifier: UUID?
    let shouldDisconnectPairingPeripheral: Bool
}

/// Owns the user-driven registration lifecycle independently of CoreBluetooth.
/// BLEManager uses every transition below, while host tests can exercise the
/// same handoff, cancellation, and single-submit decisions deterministically.
struct BLEOwnershipLifecycle {
    private(set) var phase: BLEOwnershipLifecyclePhase = .idle

    mutating func beginDiscovery() {
        phase = .discovering
    }

    mutating func endDiscovery(resumeAutoReconnect: Bool) -> Bool {
        phase = .idle
        return resumeAutoReconnect
    }

    mutating func beginPairing(
        candidateIdentifier: UUID,
        connectedIdentifier: UUID?
    ) -> Bool {
        phase = .pairing(candidateIdentifier)
        return connectedIdentifier != nil &&
            connectedIdentifier != candidateIdentifier
    }

    /// A new connection to the same candidate starts its registration over:
    /// the Bicino issues a new comparison code on every connection.
    mutating func restartPairing(for candidateIdentifier: UUID) -> Bool {
        switch phase {
        case .pairing(let identifier),
             .comparisonReady(let identifier),
             .submitting(let identifier):
            guard identifier == candidateIdentifier else { return false }
            phase = .pairing(candidateIdentifier)
            return true
        case .idle, .discovering:
            return false
        }
    }

    mutating func markComparisonReady(for candidateIdentifier: UUID) -> Bool {
        guard phase == .pairing(candidateIdentifier) else { return false }
        phase = .comparisonReady(candidateIdentifier)
        return true
    }

    mutating func beginConfirmation(for candidateIdentifier: UUID) -> Bool {
        guard phase == .comparisonReady(candidateIdentifier) else { return false }
        phase = .submitting(candidateIdentifier)
        return true
    }

    mutating func cancel(connectedIdentifier: UUID?) -> BLEOwnershipCancellation {
        let candidateIdentifier: UUID?
        switch phase {
        case .pairing(let identifier),
             .comparisonReady(let identifier),
             .submitting(let identifier):
            candidateIdentifier = identifier
        case .idle, .discovering:
            candidateIdentifier = nil
        }
        let cancellation = BLEOwnershipCancellation(
            pairingPeripheralIdentifier: candidateIdentifier,
            shouldDisconnectPairingPeripheral:
                BLEPairingCancellationPolicy.shouldDisconnect(
                    connectedPeripheralIdentifier: connectedIdentifier,
                    pairingPeripheralIdentifier: candidateIdentifier,
                    hasActivePairing: candidateIdentifier != nil
                )
        )
        phase = .discovering
        return cancellation
    }

    mutating func interrupt() {
        phase = .idle
    }

    mutating func complete() {
        phase = .idle
    }
}

enum BLEIdentityObservationPolicy {
    static func conflictingDeviceIDs(
        knownDevices: [KnownBikeComputerDevice],
        peripheralIdentifier: UUID,
        observedDeviceID: String
    ) -> Set<String> {
        Set(knownDevices.compactMap { device in
            guard device.peripheralIdentifier == peripheralIdentifier,
                  device.deviceID != observedDeviceID else { return nil }
            return device.deviceID
        })
    }
}

enum BLEReconnectBackoff {
    static func delay(
        attempt: Int,
        base: TimeInterval = 1,
        maximum: TimeInterval = 60
    ) -> TimeInterval {
        let boundedAttempt = min(max(attempt, 0), 30)
        return min(base * pow(2, Double(boundedAttempt)), maximum)
    }
}

enum BLEConnectionPersistence {
    // Keep background reconnects pending for CoreBluetooth state restoration.
    // Foreground reconnects can recover by scanning for the saved peripheral.
    static func shouldCancelTimedOutConnection(
        isPairing: Bool,
        isForegroundTrustedReconnect: Bool
    ) -> Bool {
        isPairing || isForegroundTrustedReconnect
    }

    /// CoreBluetooth may cancel a never-connected pending attempt (such as a
    /// restored `.connecting` peripheral whose Bicino is asleep) by moving its
    /// state directly to `.disconnected` without delivering `didFailToConnect`
    /// or `didDisconnectPeripheral`. Settle without a delegate callback only
    /// after the cancellation deadline has elapsed, when this recovering
    /// generation explicitly originated from a never-connected `.connecting`
    /// attempt (so no ATT write or callback can be in flight, and retired
    /// restored `.connected`/`.disconnecting` links stay fenced), and
    /// CoreBluetooth itself reports `.disconnected`.
    static func confirmsDisconnectedWithoutCallback(
        isRecovering: Bool,
        hasCancellationStarted: Bool,
        isLinkConnected: Bool,
        isBluetoothPoweredOn: Bool,
        peripheralState: CBPeripheralState,
        retrievedPeripheralState: CBPeripheralState?,
        hasPendingATTWrite: Bool,
        hasAuthenticatedSession: Bool,
        originatedFromNeverConnectedAttempt: Bool,
        hasCancellationDeadlineElapsed: Bool
    ) -> Bool {
        guard isRecovering,
              hasCancellationStarted,
              originatedFromNeverConnectedAttempt,
              hasCancellationDeadlineElapsed,
              !isLinkConnected,
              isBluetoothPoweredOn,
              !hasPendingATTWrite,
              !hasAuthenticatedSession,
              peripheralState == .disconnected else {
            return false
        }
        if let retrievedPeripheralState {
            return retrievedPeripheralState == .disconnected
        }
        return true
    }
}

enum BLEPendingHandoffPolicy {
    static func consume(_ pendingIdentifier: inout UUID?) -> UUID? {
        defer { pendingIdentifier = nil }
        return pendingIdentifier
    }
}

enum BLEDeviceOperationPolicy {
    static func canStartPairing(operationDeviceID: String?) -> Bool {
        operationDeviceID == nil
    }
}

/// What a link that ends means for a rename or deregistration that has not
/// been answered yet.
enum BLEDeviceOperationLinkLossPolicy {
    enum Outcome: Equatable {
        case none
        /// The answer is lost and the next connection reconciles the name.
        case reportUnconfirmed
        /// A lost link does not mean a failed deregistration: the answer may
        /// not have crossed the link, and a Bicino repeats its receipt in
        /// every later `INFO` answer. Reconnect and read the outcome there.
        case confirmDeregistration(deviceID: String)
    }

    static func outcome(
        pendingRenameDeviceID: String?,
        pendingDeregistrationDeviceID: String?
    ) -> Outcome {
        if let deviceID = pendingDeregistrationDeviceID {
            return .confirmDeregistration(deviceID: deviceID)
        }
        return pendingRenameDeviceID == nil ? .none : .reportUnconfirmed
    }
}

/// How a deregistration whose answer was lost is settled once the Bicino is
/// reached again, or is not reached in time.
enum BLEDeregistrationConfirmationPolicy {
    enum Resolution: Equatable {
        /// The Bicino presented its receipt, or was registered again.
        case deregistered
        /// The owner credential still authenticates: the command never applied.
        case stillRegistered
        /// The Bicino was not reached within `timeout`.
        case unreachable
    }

    /// Covers the restart that follows a deregistration, the reconnect and
    /// the identity exchange, with room for one failed attempt in between.
    static let timeout: TimeInterval = 30
    static let statusMessage = String(localized: "Reconnecting to confirm the deregistration…")
    static let unconfirmedMessage =
        String(localized: "Your Bicino disconnected before confirming the change. Reconnect to verify and try again if needed.")
    static let stillRegisteredMessage =
        String(localized: "Your Bicino is still registered to this iPhone. Deregister it again.")

    static func resolution(completedPairing: Bool) -> Resolution {
        completedPairing ? .deregistered : .stillRegistered
    }

    /// The error to show, if any. A confirmed deregistration reports its own
    /// success where the credential is removed.
    static func errorMessage(for resolution: Resolution) -> String? {
        switch resolution {
        case .deregistered: return nil
        case .stillRegistered: return stillRegisteredMessage
        case .unreachable: return unconfirmedMessage
        }
    }
}

enum BikeComputerRemovalAction: Equatable {
    case deregister
    case forget
}

enum BikeComputerRemovalPolicy {
    static func action(
        isConnected: Bool,
        isLegacy: Bool
    ) -> BikeComputerRemovalAction {
        isConnected && !isLegacy ? .deregister : .forget
    }
}

enum BLELocalForgetPolicy {
    static func acceptsCallback(
        peripheralIdentifier: UUID,
        currentIdentifier: UUID?,
        forgottenIdentifiers: Set<UUID>
    ) -> Bool {
        currentIdentifier == peripheralIdentifier &&
            !forgottenIdentifiers.contains(peripheralIdentifier)
    }

    static func shouldStopScanning(
        wasActive: Bool,
        hadPendingTransport: Bool,
        hasSuccessor: Bool
    ) -> Bool {
        (wasActive || hadPendingTransport) && !hasSuccessor
    }
}

enum BLEServiceChangeAction: Equatable {
    /// End the connection; the ordinary reconnect follows.
    case reconnect
    /// End the connection and connect to the same Bicino again, for a session
    /// that has no reconnect of its own.
    case reconnectByHandoff
    /// Too many reconnects already, and this session's services are gone:
    /// reconnect once the limit allows it.
    case reconnectLater(after: TimeInterval)
    /// Too many reconnects already, and the services this session uses were
    /// not invalidated: keep it.
    case keepConnection
}

/// An iPhone bonded for the Music screen can keep the link to its Bicino after
/// the app process that signed in has ended: iOS holds it for the Apple Media
/// Service, so the Bicino stays connected and never advertises, and a trusted
/// reconnect that waits for an advertisement waits forever. When none arrives
/// within the grace period and iOS lists the trusted Bicino as connected, the
/// app connects to that link and signs in as on any new link. The Bicino
/// answers that sign-in without a session; once the owner proof checks out it
/// ends the old session and the link, and the ordinary reconnect follows the
/// next advertisement, so a session is still only ever built on a fresh link.
enum BLESystemHeldLinkPolicy {
    /// Long enough for a link without a bond to finish its teardown and for
    /// the Bicino's next advertisement to be seen.
    static let advertisementGrace: TimeInterval = 5

    static func shouldConnect(
        trustedIdentifier: UUID?,
        systemConnectedIdentifiers: [UUID],
        hasActiveSession: Bool,
        reconnectsAutomatically: Bool
    ) -> Bool {
        guard let trustedIdentifier, !hasActiveSession, reconnectsAutomatically else {
            return false
        }
        return systemConnectedIdentifiers.contains(trustedIdentifier)
    }

    /// Wait at least `advertisementGrace` so an ordinary disconnect finishes
    /// tearing down and advertises first, and back off when repeated reconnect
    /// attempts have failed without reaching `didConnect`.
    static func checkDelay(reconnectAttempts: Int) -> TimeInterval {
        max(
            advertisementGrace,
            BLEReconnectBackoff.delay(attempt: reconnectAttempts)
        )
    }
}

/// iOS keeps a bonded iPhone's link to its Bicino after the app cancels it,
/// for the Apple Media Service. Before letting go of a signed-in link on
/// purpose (Disconnect, a Watch-direct ride, searching for another Bicino),
/// the app asks the Bicino to end it with the protected `SESSION_END`, so the
/// Bicino advertises again for the Watch or another phone. The app cancels
/// too once the Bicino has had time to act, for a Bicino that never does.
enum BLELinkEndPolicy {
    static let command = "SESSION_END"
    static let cancelDelay: TimeInterval = 1
}

/// A Bicino that lost its Bluetooth bond (firmware without the Music screen
/// erases bonds at boot, and so does a USB flash that clears its storage) is
/// still paired on the iPhone. iOS then refuses each link it tries to encrypt
/// with `peerRemovedPairingInformation` until the rider forgets the Bicino in
/// the iPhone's Bluetooth settings; the app cannot do that for them.
enum BLEBondLossPolicy {
    static var message: String {
        String(localized: "Your Bicino no longer has this iPhone's Bluetooth pairing. In the iPhone's Settings, open Bluetooth, tap the info button next to your Bicino, then Forget This Device, and connect again here.")
    }

    /// `CBErrorDomain` and `CBError.Code.peerRemovedPairingInformation`,
    /// spelled out because host test builds see a CoreBluetooth stand-in.
    static let coreBluetoothErrorDomain = "CBErrorDomain"
    static let peerRemovedPairingInformationCode = 14

    static func indicatesLostBond(_ error: Error?) -> Bool {
        guard let error = error as NSError? else { return false }
        return error.domain == coreBluetoothErrorDomain &&
            error.code == peerRemovedPairingInformationCode
    }
}

/// A bonded iPhone keeps the Bicino's attribute table between connections and
/// reads it again when the Bicino indicates Service Changed. The Bicino sends
/// that only for its whole table, so every report means the characteristics
/// this session was built on may be gone, whichever services iOS lists.
enum BLEServiceChangePolicy {
    static let repeatWindow: TimeInterval = 30
    /// A Bicino that restarts into maintenance and straight back changes its
    /// table twice in a row.
    static let reconnectsPerWindow = 2

    /// `invalidatedServices` says whether CoreBluetooth withdrew services
    /// this session had discovered. Below the limit it does not matter: a
    /// change that arrives before or during discovery lists none.
    static func action(
        reconnectsAutomatically: Bool,
        recentReconnects uptimes: [TimeInterval],
        now: TimeInterval,
        invalidatedServices: Bool
    ) -> BLEServiceChangeAction {
        // Only a new connection gives a session whose state was all built on
        // the new table. Changes that keep coming must not become a loop, and
        // a session whose services are gone must not stay either.
        let recent = recentReconnects(uptimes, now: now)
        guard recent.count >= reconnectsPerWindow else {
            return reconnectsAutomatically ? .reconnect : .reconnectByHandoff
        }
        guard invalidatedServices, let oldest = recent.min() else {
            return .keepConnection
        }
        return .reconnectLater(after: max(0, repeatWindow - (now - oldest)) + 1)
    }

    /// The reconnects still inside the window, oldest first.
    static func recentReconnects(
        _ uptimes: [TimeInterval],
        now: TimeInterval
    ) -> [TimeInterval] {
        uptimes.filter { now - $0 < repeatWindow }
    }
}

enum BLENavigationNotificationPolicy {
    static func accepts(
        isAuthenticated: Bool,
        isLegacyDevice: Bool,
        hasProtectedSession: Bool,
        isProtectedFrame: Bool
    ) -> Bool {
        guard isAuthenticated else { return false }
        if hasProtectedSession { return isProtectedFrame }
        return isLegacyDevice && !isProtectedFrame
    }
}

enum BLERestorationPolicy {
    static func selectedIdentifier(
        from available: [UUID],
        trustedIdentifier: UUID?,
        isConnectionExclusiveOperationActive: Bool = false
    ) -> UUID? {
        guard !isConnectionExclusiveOperationActive,
              let trustedIdentifier else { return nil }
        return available.contains(trustedIdentifier) ? trustedIdentifier : nil
    }

    static func identifiersToCancel(
        from available: [UUID],
        keeping selectedIdentifier: UUID
    ) -> [UUID] {
        available.filter { $0 != selectedIdentifier }
    }
}

enum DeviceOwnershipCryptoError: Error, Equatable {
    case invalidOwnerID
    case invalidDeviceID
    case invalidPublicKey
    case invalidResponse
}

struct DevicePairingMaterial {
    let deviceID: String
    let ownerKey: Data
    let comparisonCode: Int
    let confirmationCommand: String
}

struct DevicePairingSession {
    let peripheralIdentifier: UUID
    let ownerID: Data
    let deviceName: String
    private let privateKey: P256.KeyAgreement.PrivateKey

    init(peripheralIdentifier: UUID, ownerID: Data, deviceName: String) throws {
        guard ownerID.count == DeviceOwnershipProtocol.ownerIDLength else {
            throw DeviceOwnershipCryptoError.invalidOwnerID
        }
        self.peripheralIdentifier = peripheralIdentifier
        self.ownerID = ownerID
        self.deviceName = DeviceOwnershipProtocol.normalizedName(deviceName)
        privateKey = P256.KeyAgreement.PrivateKey()
    }

    init(
        peripheralIdentifier: UUID,
        ownerID: Data,
        deviceName: String,
        privateKeyRawRepresentation: Data
    ) throws {
        guard ownerID.count == DeviceOwnershipProtocol.ownerIDLength else {
            throw DeviceOwnershipCryptoError.invalidOwnerID
        }
        self.peripheralIdentifier = peripheralIdentifier
        self.ownerID = ownerID
        self.deviceName = DeviceOwnershipProtocol.normalizedName(deviceName)
        privateKey = try P256.KeyAgreement.PrivateKey(rawRepresentation: privateKeyRawRepresentation)
    }

    var pairingCommand: String {
        "PAIR|\(ownerID.ownershipHex)|\(privateKey.publicKey.x963Representation.ownershipHex)"
    }

    func matches(peripheralIdentifier: UUID) -> Bool {
        self.peripheralIdentifier == peripheralIdentifier
    }

    func material(from response: String) throws -> DevicePairingMaterial {
        let parts = response.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "PAIRING",
              let deviceID = Data(ownershipHex: parts[1]),
              deviceID.count == DeviceOwnershipProtocol.deviceIDLength,
              let devicePublicData = Data(ownershipHex: parts[2]),
              devicePublicData.count == DeviceOwnershipProtocol.publicKeyLength else {
            throw DeviceOwnershipCryptoError.invalidResponse
        }
        let devicePublicKey: P256.KeyAgreement.PublicKey
        do {
            devicePublicKey = try P256.KeyAgreement.PublicKey(x963Representation: devicePublicData)
        } catch {
            throw DeviceOwnershipCryptoError.invalidPublicKey
        }
        let appPublicData = privateKey.publicKey.x963Representation
        let transcriptHash = Self.transcriptHash(
            deviceID: deviceID,
            ownerID: ownerID,
            appPublicKey: appPublicData,
            devicePublicKey: devicePublicData
        )
        let sharedSecret = try privateKey.sharedSecretFromKeyAgreement(with: devicePublicKey)
        let ownerKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptHash,
            sharedInfo: Data("BikeComputer owner key v2".utf8),
            outputByteCount: DeviceOwnershipProtocol.ownerKeyLength
        )
        let ownerKeyData = ownerKey.withUnsafeBytes { Data($0) }
        var comparisonMessage = Data("compare|".utf8)
        comparisonMessage.append(transcriptHash)
        let comparisonDigest = Self.hmac(key: ownerKeyData, message: comparisonMessage)
        let comparisonValue = comparisonDigest.prefix(4).reduce(UInt32(0)) {
            ($0 << 8) | UInt32($1)
        }
        var confirmationMessage = Data("claim|".utf8)
        confirmationMessage.append(transcriptHash)
        let proof = Self.hmac(key: ownerKeyData, message: confirmationMessage)
        return DevicePairingMaterial(
            deviceID: parts[1].lowercased(),
            ownerKey: ownerKeyData,
            comparisonCode: Int(comparisonValue % 1_000_000),
            confirmationCommand: "CONFIRM|\(ownerID.ownershipHex)|\(proof.ownershipHex)|\(Data(deviceName.utf8).ownershipHex)"
        )
    }

    private static func transcriptHash(
        deviceID: Data,
        ownerID: Data,
        appPublicKey: Data,
        devicePublicKey: Data
    ) -> Data {
        var transcript = Data("BikeComputer ownership v2".utf8)
        transcript.append(deviceID)
        transcript.append(ownerID)
        transcript.append(appPublicKey)
        transcript.append(devicePublicKey)
        return Data(SHA256.hash(data: transcript))
    }

    private static func hmac(key: Data, message: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(
            for: message,
            using: SymmetricKey(data: key)
        )
        return Data(code)
    }
}

enum DeviceOwnerAuthenticator {
    static func serverMessage(
        deviceID: String,
        ownerID: Data,
        clientNonce: String,
        serverNonce: String
    ) -> String {
        "server2|\(deviceID)|\(ownerID.ownershipHex)|\(clientNonce)|\(serverNonce)"
    }

    static func clientMessage(
        deviceID: String,
        ownerID: Data,
        clientNonce: String,
        serverNonce: String
    ) -> String {
        "client2|\(deviceID)|\(ownerID.ownershipHex)|\(clientNonce)|\(serverNonce)"
    }

    static func revocationMessage(
        deviceID: String,
        ownerID: Data,
        nonce: String
    ) -> String {
        "revoked2|\(deviceID)|\(ownerID.ownershipHex)|\(nonce)"
    }

    static func proof(key: Data, message: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: key)
        )).ownershipHex
    }

    static func isValidProof(_ supplied: String, expected: String) -> Bool {
        guard let suppliedData = Data(ownershipHex: supplied),
              let expectedData = Data(ownershipHex: expected),
              suppliedData.count == expectedData.count else {
            return false
        }
        var difference: UInt8 = 0
        for index in suppliedData.indices {
            difference |= suppliedData[index] ^ expectedData[index]
        }
        return difference == 0
    }

    static func isValidRevocationReceipt(
        suppliedProof: String,
        key: Data,
        deviceID: String,
        ownerID: Data,
        nonce: String
    ) -> Bool {
        guard Data(ownershipHex: nonce)?.count == 16,
              Data(ownershipHex: suppliedProof)?.count == 32 else {
            return false
        }
        return isValidProof(
            suppliedProof,
            expected: proof(
                key: key,
                message: revocationMessage(
                    deviceID: deviceID,
                    ownerID: ownerID,
                    nonce: nonce
                )
            )
        )
    }
}

enum AuthenticatedBLEChannel: UInt8 {
    case auth = 1
    case navigation = 2
    case route = 3
    case gps = 4
    case settings = 5
    case workout = 6
    case rideAutomation = 7
    case screenConfiguration = 8
}

final class AuthenticatedBLEWriteSession {
    static let frameOverhead = 22

    private let writeKey: SymmetricKey
    private let notifyKey: SymmetricKey
    private var nextSequence: [AuthenticatedBLEChannel: UInt32] = [:]
    private var lastNotificationSequence: [AuthenticatedBLEChannel: UInt32] = [:]

    init(
        ownerKey: Data,
        deviceID: String,
        clientNonce: String,
        serverNonce: String
    ) {
        let context = "\(deviceID)|\(clientNonce)|\(serverNonce)"
        writeKey = SymmetricKey(data: HMAC<SHA256>.authenticationCode(
            for: Data("session2-write|\(context)".utf8),
            using: SymmetricKey(data: ownerKey)
        ))
        notifyKey = SymmetricKey(data: HMAC<SHA256>.authenticationCode(
            for: Data("session2-notify|\(context)".utf8),
            using: SymmetricKey(data: ownerKey)
        ))
    }

    func frame(payload: Data, channel: AuthenticatedBLEChannel) -> Data? {
        let (sequence, overflow) = (nextSequence[channel] ?? 0)
            .addingReportingOverflow(1)
        guard !overflow else { return nil }
        nextSequence[channel] = sequence
        let sequenceBytes: [UInt8] = [
            UInt8((sequence >> 24) & 0xFF),
            UInt8((sequence >> 16) & 0xFF),
            UInt8((sequence >> 8) & 0xFF),
            UInt8(sequence & 0xFF)
        ]
        guard let nonce = try? AES.GCM.Nonce(data: nonceData(
            channel: channel,
            sequenceBytes: sequenceBytes
        )) else { return nil }
        let aad = authenticatedData(
            prefix: "write2|",
            channel: channel,
            sequenceBytes: sequenceBytes
        )
        guard let sealed = try? AES.GCM.seal(
            payload,
            using: writeKey,
            nonce: nonce,
            authenticating: aad
        ) else { return nil }
        var frame = Data([0x53, 0x32])
        frame.append(contentsOf: sequenceBytes)
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)
        return frame
    }

    func notificationPayload(
        from frame: Data,
        channel: AuthenticatedBLEChannel
    ) -> Data? {
        guard frame.count >= Self.frameOverhead,
              frame[0] == 0x52, frame[1] == 0x32 else { return nil }
        let sequenceBytes = Array(frame[2..<6])
        let sequence = sequenceBytes.reduce(UInt32(0)) {
            ($0 << 8) | UInt32($1)
        }
        guard sequence > (lastNotificationSequence[channel] ?? 0),
              let nonce = try? AES.GCM.Nonce(data: nonceData(
                channel: channel,
                sequenceBytes: sequenceBytes
              )) else { return nil }
        let ciphertext = frame.subdata(in: 6..<(frame.count - 16))
        let tag = frame.suffix(16)
        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.SealedBox(
                nonce: nonce,
                ciphertext: ciphertext,
                tag: tag
            )
            let plaintext = try AES.GCM.open(
                box,
                using: notifyKey,
                authenticating: authenticatedData(
                    prefix: "notify2|",
                    channel: channel,
                    sequenceBytes: sequenceBytes
                )
            )
            lastNotificationSequence[channel] = sequence
            return plaintext
        } catch {
            return nil
        }
    }

    private func nonceData(
        channel: AuthenticatedBLEChannel,
        sequenceBytes: [UInt8]
    ) -> Data {
        Data([channel.rawValue, 0, 0, 0, 0, 0, 0, 0] + sequenceBytes)
    }

    private func authenticatedData(
        prefix: String,
        channel: AuthenticatedBLEChannel,
        sequenceBytes: [UInt8]
    ) -> Data {
        var data = Data(prefix.utf8)
        data.append(channel.rawValue)
        data.append(contentsOf: sequenceBytes)
        return data
    }
}

protocol DeviceCredentialStoring {
    func data(account: String) -> Data?
    @discardableResult func set(_ data: Data, account: String) -> Bool
    @discardableResult func remove(account: String) -> Bool
}

final class KeychainDeviceCredentialStore: DeviceCredentialStoring {
    private let service = "LetItRide.BikeComputer.device-ownership.v2"

    func data(account: String) -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
            return nil
        }
        return item as? Data
    }

    @discardableResult
    func set(_ data: Data, account: String) -> Bool {
        let query = baseQuery(account: account)
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }
        var addition = query
        addition[kSecValueData as String] = data
        addition[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(addition as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    func remove(account: String) -> Bool {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }
}

#if HOST_TESTING
final class InMemoryDeviceCredentialStore: DeviceCredentialStoring {
    private var values: [String: Data] = [:]
    var shouldFailRemoval = false
    func data(account: String) -> Data? { values[account] }
    func set(_ data: Data, account: String) -> Bool {
        values[account] = data
        return true
    }
    func remove(account: String) -> Bool {
        if shouldFailRemoval { return false }
        values.removeValue(forKey: account)
        return true
    }
}
#endif

final class BikeComputerDeviceRegistry {
    private enum Keys {
        static let devices = "ble.knownDevices.v2"
        static let activeDeviceID = "ble.activeDeviceID.v2"
        static let hasEverConnectedBikeComputer =
            "ble.hasEverConnectedBikeComputer.v1"
        static func provisionalConfirmed(deviceID: String) -> String {
            "ble.provisionalOwnerConfirmed.\(deviceID)"
        }
        static func provisionalReplacementAuthorized(deviceID: String) -> String {
            "ble.provisionalReplacementAuthorized.\(deviceID)"
        }
        static let installationOwnerID = "installation-owner-id"
        static func ownerKey(deviceID: String) -> String { "owner-key-\(deviceID)" }
        static func provisionalOwnerKey(deviceID: String) -> String {
            "provisional-owner-key-\(deviceID)"
        }
    }

    private let defaults: UserDefaults
    private let credentialStore: DeviceCredentialStoring

    init(
        defaults: UserDefaults = .standard,
        credentialStore: DeviceCredentialStoring? = nil
    ) {
        self.defaults = defaults
#if HOST_TESTING
        self.credentialStore = credentialStore ?? InMemoryDeviceCredentialStore()
#else
        self.credentialStore = credentialStore ?? KeychainDeviceCredentialStore()
#endif
        if !devices.isEmpty {
            defaults.set(true, forKey: Keys.hasEverConnectedBikeComputer)
        }
    }

    var devices: [KnownBikeComputerDevice] {
        get {
            guard let data = defaults.data(forKey: Keys.devices),
                  let devices = try? JSONDecoder().decode([KnownBikeComputerDevice].self, from: data) else {
                return []
            }
            return devices.sorted { $0.lastConnectedAt > $1.lastConnectedAt }
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Keys.devices)
        }
    }

    var activeDeviceID: String? {
        get { defaults.string(forKey: Keys.activeDeviceID) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Keys.activeDeviceID)
            } else {
                defaults.removeObject(forKey: Keys.activeDeviceID)
            }
        }
    }

    var hasEverConnectedBikeComputer: Bool {
        defaults.bool(forKey: Keys.hasEverConnectedBikeComputer)
    }

    func installationOwnerID() -> Data? {
        if let existing = credentialStore.data(account: Keys.installationOwnerID),
           existing.count == DeviceOwnershipProtocol.ownerIDLength {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: DeviceOwnershipProtocol.ownerIDLength)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        let ownerID = Data(bytes)
        return credentialStore.set(ownerID, account: Keys.installationOwnerID) ? ownerID : nil
    }

    func ownerKey(deviceID: String) -> Data? {
        credentialStore.data(account: Keys.ownerKey(deviceID: deviceID))
    }

    @discardableResult
    func saveOwnerKey(_ key: Data, deviceID: String) -> Bool {
        guard key.count == DeviceOwnershipProtocol.ownerKeyLength else { return false }
        return credentialStore.set(key, account: Keys.ownerKey(deviceID: deviceID))
    }

    func provisionalOwnerKey(deviceID: String) -> Data? {
        credentialStore.data(account: Keys.provisionalOwnerKey(deviceID: deviceID))
    }

    @discardableResult
    func saveProvisionalOwnerKey(_ key: Data, deviceID: String) -> Bool {
        guard key.count == DeviceOwnershipProtocol.ownerKeyLength else { return false }
        defaults.removeObject(forKey: Keys.provisionalConfirmed(deviceID: deviceID))
        defaults.removeObject(
            forKey: Keys.provisionalReplacementAuthorized(deviceID: deviceID)
        )
        return credentialStore.set(
            key,
            account: Keys.provisionalOwnerKey(deviceID: deviceID)
        )
    }

    func markProvisionalOwnerKeyConfirmed(deviceID: String) {
        defaults.set(true, forKey: Keys.provisionalConfirmed(deviceID: deviceID))
    }

    func isProvisionalOwnerKeyConfirmed(deviceID: String) -> Bool {
        defaults.bool(forKey: Keys.provisionalConfirmed(deviceID: deviceID))
    }

    func authorizeProvisionalCredentialReplacement(deviceID: String) {
        defaults.set(
            true,
            forKey: Keys.provisionalReplacementAuthorized(deviceID: deviceID)
        )
    }

    func isProvisionalCredentialReplacementAuthorized(
        deviceID: String
    ) -> Bool {
        defaults.bool(
            forKey: Keys.provisionalReplacementAuthorized(deviceID: deviceID)
        )
    }

    func hasConfirmedReplacementCredential(deviceID: String) -> Bool {
        isProvisionalOwnerKeyConfirmed(deviceID: deviceID) &&
            isProvisionalCredentialReplacementAuthorized(deviceID: deviceID) &&
            provisionalOwnerKey(deviceID: deviceID) != nil
    }

    @discardableResult
    func promoteProvisionalOwnerKey(
        deviceID: String,
        allowReplacingExisting: Bool = false
    ) -> Bool {
        guard let key = provisionalOwnerKey(deviceID: deviceID) else {
            return false
        }
        // A stable DeviceID is an identifier, not proof of continuity. Never
        // let an ordinary pairing flow replace a different credential for the
        // same ID; that requires an explicit recovery/reset flow.
        if let existing = ownerKey(deviceID: deviceID),
           existing != key,
           !allowReplacingExisting {
            return false
        }
        guard saveOwnerKey(key, deviceID: deviceID) else { return false }
        let removed = credentialStore.remove(
            account: Keys.provisionalOwnerKey(deviceID: deviceID)
        )
        if removed {
            defaults.removeObject(forKey: Keys.provisionalConfirmed(deviceID: deviceID))
            defaults.removeObject(
                forKey: Keys.provisionalReplacementAuthorized(deviceID: deviceID)
            )
        }
        return removed
    }

    func removeProvisionalOwnerKey(deviceID: String) {
        credentialStore.remove(
            account: Keys.provisionalOwnerKey(deviceID: deviceID)
        )
        defaults.removeObject(forKey: Keys.provisionalConfirmed(deviceID: deviceID))
        defaults.removeObject(
            forKey: Keys.provisionalReplacementAuthorized(deviceID: deviceID)
        )
    }

    func upsert(_ device: KnownBikeComputerDevice, makeActive: Bool = false) {
        let previous = devices
        let replacedActiveAlias = previous.contains {
            $0.peripheralIdentifier == device.peripheralIdentifier &&
                $0.deviceID == activeDeviceID
        }
        var current = previous.filter {
            $0.deviceID != device.deviceID &&
                $0.peripheralIdentifier != device.peripheralIdentifier
        }
        current.append(device)
        devices = current
        defaults.set(true, forKey: Keys.hasEverConnectedBikeComputer)
        if makeActive || activeDeviceID == nil || replacedActiveAlias ||
            !current.contains(where: { $0.deviceID == activeDeviceID }) {
            activeDeviceID = device.deviceID
        }
    }

    @discardableResult
    func remove(deviceID: String) -> Bool {
        let ownerAccount = Keys.ownerKey(deviceID: deviceID)
        let provisionalAccount = Keys.provisionalOwnerKey(deviceID: deviceID)
        let ownerKey = credentialStore.data(account: ownerAccount)
        let provisionalKey = credentialStore.data(account: provisionalAccount)

        let removedOwner = credentialStore.remove(account: ownerAccount)
        let removedProvisional = credentialStore.remove(account: provisionalAccount)
        guard removedOwner && removedProvisional else {
            // Keychain has no transaction primitive. Restore whichever secrets
            // were present so a partial deletion cannot hide a device while
            // leaving the registry and credentials out of sync.
            if let ownerKey {
                _ = credentialStore.set(ownerKey, account: ownerAccount)
            }
            if let provisionalKey {
                _ = credentialStore.set(provisionalKey, account: provisionalAccount)
            }
            return false
        }

        devices = devices.filter { $0.deviceID != deviceID }
        defaults.removeObject(forKey: Keys.provisionalConfirmed(deviceID: deviceID))
        defaults.removeObject(
            forKey: Keys.provisionalReplacementAuthorized(deviceID: deviceID)
        )
        if activeDeviceID == deviceID {
            activeDeviceID = devices.first?.deviceID
        }
        return true
    }
}

extension Data {
    init?(ownershipHex: String) {
        guard ownershipHex.count.isMultiple(of: 2) else { return nil }
        self.init(capacity: ownershipHex.count / 2)
        var index = ownershipHex.startIndex
        while index < ownershipHex.endIndex {
            let next = ownershipHex.index(index, offsetBy: 2)
            guard let byte = UInt8(ownershipHex[index..<next], radix: 16) else {
                return nil
            }
            append(byte)
            index = next
        }
    }

    var ownershipHex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

private extension Optional where Wrapped == String {
    var nilIfEmpty: String? {
        guard let self, !self.isEmpty else { return nil }
        return self
    }
}
