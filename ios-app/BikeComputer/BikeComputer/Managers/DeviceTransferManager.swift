//
//  DeviceTransferManager.swift
//  BikeComputer
//
//  Shared setup for BLE-controlled local Wi-Fi transfers.
//

import Foundation
import Combine
import CryptoKit
import Security
#if os(iOS)
import NetworkExtension
import UIKit
#endif

struct DeviceTransferSession: Equatable {
    enum Mode: String, Equatable {
        case map
        case firmware
        case debug
        case diagnostics
    }

    var operationLeaseID: UUID? = nil
    var diagnosticsStorageBackend: String? = nil
    let mode: Mode
    let baseURL: URL
    let accessPointSSID: String?
    let accessPointPassphrase: String?
    let sessionToken: String?
    let networkTransport: String?
    let networkSSID: String?
    let hotspotFallback: Bool
    let hotspotFallbackReason: String?
    let tlsCertificateSHA256: String
    let tlsIdentityVersion: UInt32
    let transferGeneration: UInt32
    let secureTransferV1: Bool
    let signedMapStreamV1: Bool
    let legacyArchivePolicy: String

    init(
        mode: Mode,
        baseURL: URL,
        accessPointSSID: String?,
        accessPointPassphrase: String? = nil,
        sessionToken: String?,
        networkTransport: String? = nil,
        networkSSID: String? = nil,
        hotspotFallback: Bool = false,
        hotspotFallbackReason: String? = nil,
        tlsCertificateSHA256: String = "",
        tlsIdentityVersion: UInt32 = 0,
        transferGeneration: UInt32 = 0,
        secureTransferV1: Bool = false,
        signedMapStreamV1: Bool = false,
        legacyArchivePolicy: String = ""
    ) {
        self.mode = mode
        self.baseURL = baseURL
        self.accessPointSSID = accessPointSSID
        self.accessPointPassphrase = accessPointPassphrase
        self.sessionToken = sessionToken
        self.networkTransport = networkTransport
        self.networkSSID = networkSSID
        self.hotspotFallback = hotspotFallback
        self.hotspotFallbackReason = hotspotFallbackReason
        self.tlsCertificateSHA256 = tlsCertificateSHA256
        self.tlsIdentityVersion = tlsIdentityVersion
        self.transferGeneration = transferGeneration
        self.secureTransferV1 = secureTransferV1
        self.signedMapStreamV1 = signedMapStreamV1
        self.legacyArchivePolicy = legacyArchivePolicy
    }
}

enum DeviceTransferSecurityError: LocalizedError, Equatable {
    case secureTransferRequired
    case signedMapStreamRequired

    var errorDescription: String? {
        switch self {
        case .secureTransferRequired:
            return String(localized: "This transfer requires newer Bicino firmware with BLE-pinned HTTPS. Update the device firmware and try again.")
        case .signedMapStreamRequired:
            return String(localized: "Unsigned map archives are no longer supported. Update the device firmware and regenerate this map as a signed stream.")
        }
    }
}

enum RemoteDebugHotspotFallbackReason: String {
    case endpointUnreachable = "endpoint_unreachable"

    var commandCode: String {
        switch self {
        case .endpointUnreachable: return "e"
        }
    }
}

struct RemoteDebugLANCredentials: Codable, Equatable {
    static let maximumSSIDBytes = 32
    static let minimumPasswordBytes = 8
    static let maximumPasswordBytes = 63
    static let debugCommandPrefix = "enter|debug|lan1|"
    static let diagnosticsCommandPrefix = "enter|diagnostics|lan1|"

    let ssid: String
    let password: String

    init?(ssid: String, password: String) {
        let ssidBytes = Data(ssid.utf8)
        let passwordBytes = Data(password.utf8)
        guard !ssidBytes.isEmpty,
              ssidBytes.count <= Self.maximumSSIDBytes,
              !ssid.contains("\0"),
              passwordBytes.count <= Self.maximumPasswordBytes,
              !password.contains("\0"),
              passwordBytes.isEmpty ||
                passwordBytes.count >= Self.minimumPasswordBytes else {
            return nil
        }
        self.ssid = ssid
        self.password = password
    }

    func commandPayload(for mode: DeviceTransferSession.Mode) -> Data {
        let ssidBytes = Data(ssid.utf8)
        let passwordBytes = Data(password.utf8)
        let prefix = mode == .diagnostics
            ? Self.diagnosticsCommandPrefix
            : Self.debugCommandPrefix
        var payload = Data(prefix.utf8)
        payload.append(UInt8(ssidBytes.count))
        payload.append(UInt8(passwordBytes.count))
        payload.append(ssidBytes)
        payload.append(passwordBytes)
        return payload
    }

    var commandPayload: Data { commandPayload(for: .debug) }
}

struct RemoteDebugLANCredentialStore {
    private static let service =
        "LetItRide.BikeComputer.remoteDebugLAN.v1"
    private static let account = "preferred-network"

    func load() -> RemoteDebugLANCredentials? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let decoded = try? JSONDecoder().decode(
                RemoteDebugLANCredentials.self,
                from: data
              ),
              let validated = RemoteDebugLANCredentials(
                ssid: decoded.ssid,
                password: decoded.password
              ) else { return nil }
        return validated
    }

    @discardableResult
    func save(_ credentials: RemoteDebugLANCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else {
            return false
        }
        let query = baseQuery()
        let update = [kSecValueData as String: data]
        let updated = SecItemUpdate(
            query as CFDictionary,
            update as CFDictionary
        )
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    func remove() -> Bool {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrSynchronizable as String: false,
        ]
    }
}

enum DeviceDiagnosticsRejectionPolicy {
    static func isSessionEntryFailure(code: String) -> Bool {
        // Markers share DSTS.lastError with transfer control, but recorder
        // admission failure is not authority over a diagnostics enter request.
        // Retain the error for its consumers; do not clear shared status or
        // weaken secure-session validation or any genuine entry rejection.
        !code.isEmpty && code != "marker_rejected" && code != "diagnostics_exit_unconfirmed"
    }

    static func rejectedBeforeSession(_ error: Error, currentMode: String) -> Bool {
        guard case let .rejected(code, _)? = error as? RemoteDeviceDebugError else { return false }
        return currentMode.isEmpty && isSessionEntryFailure(code: code)
    }

    static func message(code: String, fallback: String?) -> String {
        let explanation: String
        switch code {
        case "diagnostics_mount_failed":
            explanation = "Your Bicino could not mount diagnostics storage."
        case "diagnostics_card_missing":
            explanation = "Your Bicino did not detect the removable card."
        case "diagnostics_writable_probe_failed":
            explanation = "Diagnostics storage mounted, but its writable probe failed."
        case "diagnostics_flush_failed":
            explanation = "Your Bicino could not flush the active diagnostics checkpoint."
        case "diagnostics_close_failed":
            explanation = "Your Bicino could not close the active diagnostics checkpoint."
        case "diagnostics_seal_timeout":
            explanation = "Your Bicino timed out while draining diagnostics records."
        case "diagnostics_seal_failed":
            explanation = "Your Bicino could not seal a readable diagnostics checkpoint."
        case "diagnostics_index_unreadable":
            explanation = "Your Bicino found a non-empty diagnostics chunk that could not be read safely."
        default:
            explanation = fallback.flatMap { $0.isEmpty ? nil : $0 } ?? code
        }
        return "\(explanation) [\(code)]"
    }
}

enum RemoteDeviceDebugError: LocalizedError, Equatable {
    case deviceNotReady
    case unsupportedFirmware
    case transferCommandNotSent
    case rejected(code: String, message: String)
    case missingDiagnosticsSession
    case diagnosticsExitUnconfirmed
    case missingSession

    var errorDescription: String? {
        switch self {
        case .deviceNotReady:
            return "Your Bicino is not authenticated and ready."
        case .unsupportedFirmware:
            return "The connected firmware does not support remote device debugging."
        case .transferCommandNotSent:
            return "The remote-debug request could not be sent."
        case .rejected(_, let message):
            return message
        case .diagnosticsExitUnconfirmed:
            return "The device did not confirm that the diagnostics session ended."
        case .missingDiagnosticsSession:
            return "The device did not return a fresh diagnostics session."
        case .missingSession:
            return "The device did not return a fresh remote-debug session."
        }
    }

    var diagnosticCode: String {
        switch self {
        case .deviceNotReady: return "device_not_ready"
        case .unsupportedFirmware: return "unsupported_firmware"
        case .transferCommandNotSent: return "transfer_command_not_sent"
        case .rejected(let code, _): return code
        case .diagnosticsExitUnconfirmed: return "diagnostics_exit_unconfirmed"
        case .missingDiagnosticsSession: return "missing_session"
        case .missingSession: return "missing_session"
        }
    }
}

enum DeviceDiagnosticsHotspotFallbackPolicy {
    static let maximumAttemptCount = 2

    static func shouldRetry(error: Error) -> Bool {
        guard let remoteError = error as? RemoteDeviceDebugError else {
            return false
        }
        switch remoteError {
        case .missingDiagnosticsSession:
            return true
        case .rejected(let code, _):
            return [
                "diagnostics_worker_stopping",
                "http_worker_stopping",
                "transfer_stopping",
            ].contains(code)
        default:
            return false
        }
    }
}

enum RemoteDeviceDebugSessionPolicy {
    @MainActor
    static func activeSession(bleManager: BLEManager) -> DeviceTransferSession? {
        guard bleManager.deviceTransferMode == DeviceTransferSession.Mode.debug.rawValue,
              let baseURL = bleManager.deviceTransferBaseURL,
              let rawToken = bleManager.deviceTransferSessionToken,
              let token = DeviceTransferSecurityPolicy
                .normalizedTransferToken(rawToken),
              let certificateSHA256 =
                bleManager.deviceTransferTLSCertificateSHA256,
              DeviceTransferSecurityPolicy.validate(
                baseURL: baseURL,
                certificateSHA256: certificateSHA256,
                identityVersion:
                    bleManager.deviceTransferTLSIdentityVersion,
                transferGeneration: bleManager.deviceTransferGeneration,
                secureTransferV1:
                    bleManager.supportsSecureDeviceTransferV1
              ) else { return nil }
        return DeviceTransferSession(
            mode: .debug,
            baseURL: baseURL,
            accessPointSSID: bleManager.deviceTransferAccessPointSSID,
            accessPointPassphrase: bleManager.deviceTransferAccessPointPassphrase,
            sessionToken: token,
            networkTransport: bleManager.deviceTransferNetworkTransport,
            networkSSID: bleManager.deviceTransferNetworkSSID,
            hotspotFallback: bleManager.deviceTransferUsedHotspotFallback,
            hotspotFallbackReason:
                bleManager.deviceTransferHotspotFallbackReason,
            tlsCertificateSHA256: certificateSHA256,
            tlsIdentityVersion:
                bleManager.deviceTransferTLSIdentityVersion,
            transferGeneration: bleManager.deviceTransferGeneration,
            secureTransferV1: bleManager.supportsSecureDeviceTransferV1,
            signedMapStreamV1: bleManager.supportsSignedMapStreamV1,
            legacyArchivePolicy:
                bleManager.deviceTransferLegacyArchivePolicy ?? ""
        )
    }

    static func pageURL(for session: DeviceTransferSession) -> URL? {
        guard session.mode == .debug,
              session.secureTransferV1,
              DeviceTransferSecurityPolicy.validate(
                baseURL: session.baseURL,
                certificateSHA256: session.tlsCertificateSHA256,
                identityVersion: session.tlsIdentityVersion,
                transferGeneration: session.transferGeneration,
                secureTransferV1: session.secureTransferV1
              ) else { return nil }
        return session.baseURL
            .appendingPathComponent("device-debug", isDirectory: true)
    }

    static func hasSameAuthorizationIdentity(
        _ candidate: DeviceTransferSession?,
        as expected: DeviceTransferSession
    ) -> Bool {
        guard let candidate,
              candidate.mode == .debug,
              expected.mode == .debug,
              let candidateToken = candidate.sessionToken,
              let expectedToken = expected.sessionToken,
              DeviceTransferSecurityPolicy.normalizedTransferToken(
                candidateToken
              ) == candidateToken,
              DeviceTransferSecurityPolicy.normalizedTransferToken(
                expectedToken
              ) == expectedToken,
              pageURL(for: candidate) != nil,
              pageURL(for: expected) != nil else {
            return false
        }
        return candidate.baseURL == expected.baseURL &&
            candidateToken == expectedToken &&
            candidate.tlsCertificateSHA256 ==
                expected.tlsCertificateSHA256 &&
            candidate.tlsIdentityVersion == expected.tlsIdentityVersion &&
            candidate.transferGeneration == expected.transferGeneration &&
            candidate.secureTransferV1 == expected.secureTransferV1
    }

    static func sessionDetails(
        for session: DeviceTransferSession,
        target: String,
        deviceName: String
    ) -> String {
        [
            "Mode: \(session.mode.rawValue)",
            "Target: \(target.isEmpty ? "unknown" : target)",
            "Device: \(deviceName.isEmpty ? "unknown" : deviceName)",
            "SSID: \(session.accessPointSSID ?? "not provided")",
            "Network: \(session.networkTransport ?? "unknown")",
            "Network SSID: \(session.networkSSID ?? "not provided")",
            "Hotspot fallback: \(session.hotspotFallback ? "yes" : "no")",
            "Fallback reason: \(session.hotspotFallbackReason ?? "none")",
            "Base URL: \(session.baseURL.absoluteString)",
            "Token: present (not copied)",
        ].joined(separator: "\n")
    }
}

enum DeviceTransferHandshakePolicy {
    static let attemptCount = 32
    // Starting Wi-Fi in firmware maintenance can temporarily drop BLE. Keep
    // the transfer-entry handshake alive long enough for the accessory to
    // finish network startup and for CoreBluetooth to reconnect.
    static let firmwareAttemptCount = 120
    static let firmwareRetryIntervalNanoseconds: UInt64 = 500_000_000
    static let remoteDebugAttemptCount = 64
    static let retryIntervalNanoseconds: UInt64 = 250_000_000
    static let remoteDebugExitAttemptCount = 32

    static func shouldRequestStatus(attempt: Int) -> Bool {
        attempt > 0 && attempt % 4 == 0
    }

}

enum MapTransferStartupPolicy {
    // Map entry includes a storage checkpoint/remount, Wi-Fi startup and a
    // chunked authenticated status response. Mode alone is not readiness.
    // One monotonic deadline covers all of that work; progress never renews it.
    static let timeout: TimeInterval = 30
    static let statusPollInterval: TimeInterval = 2
    static let observationInterval: TimeInterval = 0.125

    @MainActor
    static func waitForSession<Session>(
        clock: () -> TimeInterval,
        sleep: (UInt64) async throws -> Void,
        session: () throws -> Session?,
        requestStatus: () -> Void
    ) async throws -> Session? {
        let started = clock()
        let deadline = started + timeout
        var nextStatusPoll = started + statusPollInterval
        while true {
            try Task.checkCancellation()
            guard clock() <= deadline else { return nil }
            if let ready = try session() { return ready }
            let remaining = deadline - clock()
            guard remaining > 0 else { return nil }
            if clock() >= nextStatusPoll {
                requestStatus()
                // Do not burst delayed polls or restart chunked responses.
                nextStatusPoll = clock() + statusPollInterval
            }
            try await sleep(UInt64(min(observationInterval, remaining) * 1_000_000_000))
        }
    }
}

enum DeviceTransferServerProbePolicy {
    // Firmware permits a pinned TLS handshake to occupy the single transfer
    // worker for five seconds. The client must outlive that server budget.
    static let requestTimeout: TimeInterval = 8
    static let resourceTimeout: TimeInterval = 10
    static let absoluteTimeout: TimeInterval = 20
    static let retryDelaysNanoseconds: [UInt64] = [
        0,
        750_000_000,
        2_000_000_000,
    ]

    // An accepted association is not IP/route readiness. Fast -1009 failures
    // must not consume the full budget after only three requests.
    static func retryDelayNanoseconds(after attempt: Int) -> UInt64 {
        retryDelaysNanoseconds[min(attempt, retryDelaysNanoseconds.count - 1)]
    }

    @MainActor
    static func waitForReadiness(
        timeout: TimeInterval,
        clock: () -> TimeInterval,
        sleep: (UInt64) async throws -> Void,
        probe: (TimeInterval) async throws -> DeviceTransferServerProbeResult,
        observe: (Int, TimeInterval, TimeInterval, DeviceTransferServerProbeResult) -> Void,
        abandon: (Int, TimeInterval, DeviceTransferServerProbeResult) -> Bool = { _, _, _ in false }
    ) async throws -> DeviceTransferServerProbeResult {
        let started = clock()
        let deadline = started + timeout
        var attempt = 0
        var last = DeviceTransferServerProbeResult(
            outcome: .transportError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut),
            diagnostics: DeviceTransferPinnedSessionSnapshot()
        )
        while clock() < deadline {
            try Task.checkCancellation()
            let delay = retryDelayNanoseconds(after: attempt)
            if delay > 0 {
                let remaining = deadline - clock()
                guard remaining > 0 else { break }
                try await sleep(min(delay, UInt64(remaining * 1_000_000_000)))
            }
            try Task.checkCancellation()
            let remaining = deadline - clock()
            guard remaining > 0 else { break }
            attempt += 1
            last = try await probe(min(requestTimeout, remaining))
            observe(attempt, max(0, clock() - started), max(0, deadline - clock()), last)
            if last.isReady || !last.shouldRetry { return last }
            // The caller can end the window early when the probes show that
            // the association itself is stale and a fresh join comes next.
            if abandon(attempt, max(0, clock() - started), last) { return last }
        }
        return last
    }

    static func makeSessionConfiguration(
        resourceTimeout: TimeInterval = resourceTimeout
    ) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        // Keep one attempt-scoped, proxy-free session. The device closes each
        // HTTP response, but retaining the session avoids client-side route and
        // delegate churn while the accepted Wi-Fi configuration settles. The
        // exact accessory SSID is observed before this session is created, so
        // start each local request immediately. Waiting for system connectivity
        // can otherwise consume the full probe window on an accessory AP with
        // no internet path without starting a network load.
        configuration.connectionProxyDictionary = [:]
        configuration.allowsCellularAccess = false
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        return configuration
    }
}

enum DeviceTransferNetworkObservation: String, Equatable, Sendable {
    case target
    case other
    case unavailable

    static func classify(
        currentSSID: String?,
        expectedSSID: String
    ) -> DeviceTransferNetworkObservation {
        guard let currentSSID, !currentSSID.isEmpty else { return .unavailable }
        return currentSSID == expectedSSID ? .target : .other
    }
}

enum DeviceTransferServerProbeOutcome: Equatable, Sendable {
    case ready
    case invalidPinnedSession
    case invalidResponse
    case httpStatus(Int)
    case transportError(domain: String, code: Int)
}

struct DeviceTransferServerProbeResult: Equatable, Sendable {
    let outcome: DeviceTransferServerProbeOutcome
    let diagnostics: DeviceTransferPinnedSessionSnapshot

    var isReady: Bool {
        outcome == .ready
    }

    /// The request failed before any connection was attempted: the phone has
    /// no route to the accessory address, as when it holds a stale
    /// association with an AP the device has since restarted.
    var indicatesNoRoute: Bool {
        guard case .transportError(let domain, let code) = outcome else {
            return false
        }
        return domain == NSURLErrorDomain &&
            code == NSURLErrorNotConnectedToInternet &&
            !diagnostics.connectStarted &&
            !diagnostics.tlsStarted
    }

    var shouldRetry: Bool {
        guard case .transportError = outcome else { return false }
        switch diagnostics.tlsChallengeOutcome {
        case .hostMismatch,
             .invalidExpectedFingerprint,
             .missingServerTrust,
             .certificateMismatch,
             .defaultHandling:
            return false
        case .accepted, nil:
            return true
        }
    }

    var diagnosticCode: String {
        switch outcome {
        case .ready:
            return "ready"
        case .invalidPinnedSession:
            return "invalid_pinned_session"
        case .invalidResponse:
            return "invalid_http_response"
        case .httpStatus(let status):
            return "http_\(status)"
        case .transportError(let domain, let code):
            switch diagnostics.tlsChallengeOutcome {
            case .hostMismatch:
                return "tls_host_mismatch"
            case .invalidExpectedFingerprint:
                return "invalid_pinned_session"
            case .missingServerTrust:
                return "tls_trust_missing"
            case .certificateMismatch:
                return "tls_certificate_mismatch"
            case .defaultHandling:
                return "tls_challenge_unexpected"
            case .accepted:
                return "pinned_tls_transport_failed"
            case nil:
                if diagnostics.tlsStarted && !diagnostics.tlsCompleted {
                    return "tls_incomplete"
                }
                if diagnostics.tlsCompleted {
                    return "tls_completed_transport_failed"
                }
                if diagnostics.connectStarted &&
                    !diagnostics.connectCompleted {
                    return "connection_incomplete"
                }
                if diagnostics.connectCompleted {
                    return "tcp_connected_tls_not_started"
                }
                if domain == NSURLErrorDomain &&
                    code == NSURLErrorSecureConnectionFailed {
                    return "tls_secure_connection_failed_before_challenge"
                }
                if diagnostics.waitedForConnectivity {
                    return "connectivity_wait_without_network_load"
                }
                guard diagnostics.metricsAvailable else { return "transport_metrics_unavailable" }
                guard diagnostics.transactionCount > 0 else { return "transport_no_transaction_metrics" }
                return "network_not_started"
            }
        }
    }

    func diagnosticMessage(
        networkObservation: DeviceTransferNetworkObservation
    ) -> String {
        let networkPrefix: String
        switch networkObservation {
        case .target:
            networkPrefix = "accessory Wi-Fi association confirmed"
        case .other:
            return "accessory Wi-Fi association was not confirmed"
        case .unavailable:
            networkPrefix = "current Wi-Fi information was unavailable"
        }

        switch outcome {
        case .ready:
            return "device transfer server is ready"
        case .invalidPinnedSession:
            return "\(networkPrefix); the BLE-pinned HTTPS session was invalid"
        case .invalidResponse:
            return "\(networkPrefix); the pinned endpoint returned an invalid HTTP response"
        case .httpStatus(let status):
            return "\(networkPrefix); pinned HTTPS returned HTTP \(status)"
        case .transportError(let domain, let code):
            return "\(networkPrefix); no authenticated pinned HTTP 200 " +
                "(\(diagnosticCode), \(domain) \(code))"
        }
    }
}

/// The firmware keeps a map or diagnostics session through a loss of the
/// owner BLE link for a bounded window (15 s from the loss, moved to 15 s from
/// each returning link, never past 45 s after the loss) and adopts the same
/// owner's next authenticated link. An operation lease bound to the lost link
/// is rebound to the replacing link once that link's fresh transfer status
/// shows the very session the lease authorized (mode, token and generation),
/// so the session exit and any later request go to the device over the new
/// link instead of stranding the cleanup as a stale owner.
enum DeviceTransferLinkRebindPolicy {
    /// The firmware's window: 15 s from the loss, moved to 15 s from each BLE
    /// link that appears while it is open, never later than 45 s after the
    /// loss. A link that has not shown the session by then will not, because
    /// the device has torn it down.
    static let linkWindow: TimeInterval = 15
    static let windowCap: TimeInterval = 45
    static let statusRequestInterval: TimeInterval = 2
    static let observationIntervalNanoseconds: UInt64 = 250_000_000

    enum Decision: String, Equatable {
        case keep
        case wait
        case rebind
        case stale
    }

    struct Link: Equatable {
        let navigationReady: Bool
        let deviceID: String?
        let connectionEpoch: UInt64
        /// 0 until the first transfer status arrived on this link.
        let statusRevision: UInt64
        let mode: String
        let sessionToken: String?
        let transferGeneration: UInt32
    }

    static func decision(
        leaseDeviceID: String,
        leaseMode: String,
        leaseEpoch: UInt64,
        authorizedToken: String?,
        authorizedGeneration: UInt32?,
        link: Link
    ) -> Decision {
        if link.connectionEpoch == leaseEpoch { return .keep }
        // A session that never authorized a token has nothing to carry over.
        guard let authorizedToken, let authorizedGeneration else { return .stale }
        if let deviceID = link.deviceID, deviceID != leaseDeviceID { return .stale }
        guard link.navigationReady, link.deviceID == leaseDeviceID,
              link.statusRevision != 0 else { return .wait }
        let sameSession = link.mode == leaseMode &&
            link.sessionToken == authorizedToken &&
            link.transferGeneration == authorizedGeneration
        return sameSession ? .rebind : .stale
    }

    /// The moment the firmware gives the kept session up, mirrored from the
    /// loss and the last link that came back since; a connect before the loss
    /// is the lost link itself and does not extend anything.
    static func deadline(
        lossUptime: TimeInterval,
        lastConnectUptime: TimeInterval?
    ) -> TimeInterval {
        var deadline = lossUptime + linkWindow
        if let lastConnectUptime, lastConnectUptime > lossUptime {
            deadline = max(deadline, lastConnectUptime + linkWindow)
        }
        return min(deadline, lossUptime + windowCap)
    }

    static func expired(
        now: TimeInterval,
        lossUptime: TimeInterval,
        lastConnectUptime: TimeInterval?
    ) -> Bool {
        now >= deadline(lossUptime: lossUptime, lastConnectUptime: lastConnectUptime)
    }

    /// The replacing link is the same device and its fresh transfer status
    /// shows no session at all: the session was already ended (the HTTP exit
    /// of a completed download runs before the BLE cleanup), so there is
    /// nothing left to exit and the cleanup is complete on the remote side.
    static func remoteCleared(leaseDeviceID: String, link: Link) -> Bool {
        link.navigationReady && link.deviceID == leaseDeviceID &&
            link.statusRevision != 0 && link.mode.isEmpty &&
            link.sessionToken?.isEmpty != false
    }

    static func shouldRequestStatus(
        now: TimeInterval,
        lastRequest: TimeInterval?
    ) -> Bool {
        guard let lastRequest else { return true }
        return now - lastRequest >= statusRequestInterval
    }
}

enum DeviceNetworkJoinPolicy {
    /// What the phone says while Bicino's network starts, before iOS asks.
    static var preparingText: String {
        String(localized: "Getting Bicino’s Wi-Fi ready. Your iPhone will ask to join it.")
    }
    static let applyAttemptCount = 2
    static let configurationSettleDelayNanoseconds: UInt64 = 500_000_000
    // iOS can accept a persistent configuration for a network it will not
    // auto-join (a no-internet accessory AP it has seen often). A retry after
    // such an accepted-but-unassociated attempt joins once explicitly, after a
    // longer settle so the removal of the previous configuration is complete.
    static let unassociatedRetrySettleDelayNanoseconds: UInt64 = 2_000_000_000
    // Diagnostics has a five-minute idle window. Leave the shorter maintenance
    // budget alone, including the time needed to associate and prove identity.
    static func configurationApplyTimeout(for mode: DeviceTransferSession.Mode) -> TimeInterval {
        mode == .diagnostics ? 120 : 60
    }

    static func shouldRestartHotspot(
        mode: DeviceTransferSession.Mode, attempt: Int, resolution: ApplyResolution,
        accepted: Bool, observation: DeviceTransferNetworkObservation
    ) -> Bool {
        // A hidden SSID (.unavailable) still needs a pinned probe. Never
        // restart on a denial, an outstanding callback, or a failed probe.
        mode == .diagnostics && attempt == 0 && resolution == .callback &&
            accepted && observation == .other
    }

    static func isFreshDiagnosticsHotspot(
        _ next: DeviceTransferSession, replacing old: DeviceTransferSession
    ) -> Bool {
        next.mode == .diagnostics && next.networkTransport == "hotspot" &&
            next.baseURL.host == "192.168.4.1" && next.accessPointSSID == old.accessPointSSID &&
            next.transferGeneration != old.transferGeneration &&
            next.sessionToken != nil && next.sessionToken != old.sessionToken
    }
    static let currentNetworkFetchTimeout: TimeInterval = 2
    static let associationObservationTimeout: TimeInterval = 12
    static let associationObservationRetryNanoseconds: UInt64 = 250_000_000
    static let applyObservationIntervalNanoseconds: UInt64 = 2_000_000_000
    static let hotspotErrorDomain = "NEHotspotConfigurationErrorDomain"
    static let joinErrorDomain = "Bicino.DeviceNetworkJoin"
    static let configurationApplyTimeoutCode = 1

    static func isAlreadyAssociated(
        domain: String,
        code: Int,
        message: String
    ) -> Bool {
        (domain == hotspotErrorDomain && code == 13) ||
            message.localizedCaseInsensitiveContains("already")
    }

    static func shouldRetry(domain: String, code: Int) -> Bool {
        if domain == joinErrorDomain && code == configurationApplyTimeoutCode {
            // The system may still complete a timed-out apply. Do not start a
            // concurrent second apply while that first request is unresolved.
            return false
        }
        guard domain == hotspotErrorDomain else { return true }
        // Retry only internal and unknown failures. A pending request (9)
        // still belongs to iOS, even across a process restart.
        return code == 8 || code == 11
    }

    static func hasAnotherAssociationAttempt(after attempt: Int) -> Bool {
        attempt + 1 < applyAttemptCount
    }

    static func diagnosticMessage(
        domain: String,
        code: Int,
        message: String
    ) -> String {
        "\(message) [\(domain) \(code)]"
    }

    static func configurationApplyTimeoutError(after timeout: TimeInterval) -> NSError {
        NSError(
            domain: joinErrorDomain,
            code: configurationApplyTimeoutCode,
            userInfo: [
                NSLocalizedDescriptionKey:
                    String(localized: "Device Wi-Fi configuration did not complete within \(Int(timeout)) seconds.")
            ]
        )
    }

    static let savedConfigurationsFetchTimeout: TimeInterval = 1

    /// A saved configuration is removed before the first application, and the
    /// removal needs time to finish. With none saved there is nothing to wait
    /// for. `nil` means iOS did not say, which counts as saved.
    static func clearsSavedConfiguration(
        ssid: String, savedSSIDs: [String]?, afterStaleAssociation stale: Bool
    ) -> Bool {
        stale || savedSSIDs?.contains(ssid) != false
    }

    // Joining a network takes iOS several seconds, and it asks the rider
    // first. An application accepted almost at once without that question has
    // not joined anything yet, and usually never will: a phone that shares its
    // Personal Hotspot accepts and stays off the network. It gets several
    // seconds to prove otherwise, not the full window of a normal join.
    static let quickAcceptanceLimit: TimeInterval = 1.5
    static let quickAcceptanceObservationTimeout: TimeInterval = 6
    static let quickAcceptanceNoRouteProbeLimit = 3

    static func isQuickAcceptance(
        accepted: Bool, resolution: ApplyResolution, elapsed: TimeInterval, promptShown: Bool
    ) -> Bool {
        accepted && resolution == .callback && !promptShown && elapsed < quickAcceptanceLimit
    }

    static func associationTimeout(quickAcceptance: Bool) -> TimeInterval {
        quickAcceptance ? quickAcceptanceObservationTimeout : associationObservationTimeout
    }

    /// Ends the probe window of a quick acceptance whose network was never
    /// seen. Any probe that finds a route restarts the count.
    static func quickAcceptanceFailed(
        quickAcceptance: Bool, observation: DeviceTransferNetworkObservation,
        consecutiveNoRouteProbes: Int
    ) -> Bool {
        quickAcceptance && observation != .target &&
            consecutiveNoRouteProbes >= quickAcceptanceNoRouteProbeLimit
    }

    /// The phone never appeared on the network and had no route to it, so the
    /// failure is the join, not Bicino's server.
    static func neverJoined(
        observation: DeviceTransferNetworkObservation, probe: DeviceTransferServerProbeResult
    ) -> Bool {
        observation != .target && probe.indicatesNoRoute
    }

    static func acceptedWithoutAssociation(
        applyAccepted: Bool,
        observation: DeviceTransferNetworkObservation
    ) -> Bool {
        applyAccepted && observation != .target
    }

    static func retryJoinsOnce(
        afterAcceptedWithoutAssociation previous: Bool,
        afterStaleAssociation stale: Bool = false
    ) -> Bool {
        previous || stale
    }

    static func retrySettleDelayNanoseconds(
        afterAcceptedWithoutAssociation previous: Bool,
        afterStaleAssociation stale: Bool = false
    ) -> UInt64 {
        (previous || stale) ? unassociatedRetrySettleDelayNanoseconds
                            : configurationSettleDelayNanoseconds
    }

    // iOS can keep reporting the accessory SSID as the current network after
    // the device restarted its AP for a new session: the phone holds the old
    // association, the new AP never sees it join, and every pinned probe fails
    // before a connection starts. A healthy association answers by the third
    // probe, about four seconds in. A confirmed association still without a
    // route after this many consecutive no-route probes and this much time is
    // stale: it gets one explicit re-join per join (configuration removed,
    // then one join-once application) instead of the rest of the probe window.
    static let staleAssociationProbeCount = 4
    static let staleAssociationMinimumElapsed: TimeInterval = 6
    static let staleAssociationRejoinLimit = 1

    static func consecutiveNoRouteProbes(
        after previous: Int,
        probe: DeviceTransferServerProbeResult
    ) -> Int {
        probe.indicatesNoRoute ? previous + 1 : 0
    }

    static func staleAssociationSuspected(
        observation: DeviceTransferNetworkObservation,
        consecutiveNoRouteProbes: Int,
        elapsed: TimeInterval
    ) -> Bool {
        observation == .target &&
            consecutiveNoRouteProbes >= staleAssociationProbeCount &&
            elapsed >= staleAssociationMinimumElapsed
    }

    static func rejoinsAfterStaleAssociation(rejoinsUsed: Int) -> Bool {
        rejoinsUsed < staleAssociationRejoinLimit
    }

    /// Fields of the `wifi_apply` record written when a confirmed association
    /// is abandoned as stale before the explicit re-join.
    static func staleRejoinFields(
        consecutiveNoRouteProbes: Int,
        elapsed: TimeInterval
    ) -> [String: String] {
        [
            "phase": "stale_rejoin",
            "result": "stale_association",
            "kind": "join_once",
            "consecutiveEarlyFailures": String(consecutiveNoRouteProbes),
            "durationMs": String(Int(elapsed * 1_000)),
        ]
    }

    enum ApplyResolution: String, Equatable, CaseIterable {
        case callback
        case associated
        case timeout
        /// No system apply was issued: the operation lease was gone or an
        /// earlier apply is still outstanding under the no-overlap rule.
        case refused
    }

    enum ApplyWaitDecision: String, Equatable {
        case continueWaiting
        case associated
        case timedOut
    }

    /// iOS can leave an accepted configuration unconfirmed for longer than the
    /// association itself takes. Observing the active network while the system
    /// completes the apply lets a confirmed association proceed to the pinned
    /// probe without waiting for that late callback.
    static func applyWaitDecision(
        elapsed: TimeInterval,
        observation: DeviceTransferNetworkObservation,
        timeout: TimeInterval
    ) -> ApplyWaitDecision {
        if observation == .target { return .associated }
        if elapsed >= timeout { return .timedOut }
        return .continueWaiting
    }

    /// Fields of the `wifi_apply` record written when the system callback
    /// arrives after the wait already ended by timeout or by observation.
    static func lateCallbackFields(
        error: NSError?,
        elapsed: TimeInterval
    ) -> [String: String] {
        var fields = [
            "phase": "late_callback",
            "applyResult": error == nil ? "accepted" : "error",
            "durationMs": String(Int(elapsed * 1_000)),
        ]
        if let error {
            fields["applyErrorDomain"] = error.domain
            fields["applyErrorCode"] = String(error.code)
        }
        return fields
    }

    static func makeHotspotConfiguration<Configuration>(
        ssid: String,
        passphrase: String?,
        open: (String) -> Configuration,
        secured: (String, String) -> Configuration
    ) -> Configuration {
        if let passphrase, !passphrase.isEmpty {
            return secured(ssid, passphrase)
        }
        return open(ssid)
    }

#if os(iOS)
    static func hotspotConfiguration(
        ssid: String,
        passphrase: String?
    ) -> NEHotspotConfiguration {
        makeHotspotConfiguration(
            ssid: ssid,
            passphrase: passphrase,
            open: { NEHotspotConfiguration(ssid: $0) },
            secured: {
                NEHotspotConfiguration(ssid: $0, passphrase: $1, isWEP: false)
            }
        )
    }
#endif
}

/// Splits the time after `apply()` into iOS's own work and the rider's. The
/// Join message belongs to the system, so the app sees it only as becoming
/// inactive and active again. Another interruption looks the same.
struct DeviceNetworkPromptTimeline {
    enum Phase: String { case shown = "prompt_shown", closed = "prompt_closed" }
    private(set) var wasShown = false
    private var isClosed = false

    mutating func appBecameInactive() -> Phase? {
        guard !wasShown else { return nil }
        wasShown = true
        return .shown
    }

    mutating func appBecameActive() -> Phase? {
        guard wasShown, !isClosed else { return nil }
        isClosed = true
        return .closed
    }
}

/// The task owns its wait. Only the real iOS callback releases the
/// coordinator's application claim, even if the task stops waiting first.
@MainActor
final class DeviceNetworkApplyGate {
    typealias Resolution = DeviceNetworkJoinPolicy.ApplyResolution
    private var continuation: CheckedContinuation<(NSError?, Resolution), Error>?
    var isPending: Bool { continuation != nil }

    func wait(start: () throws -> Void) async throws -> (NSError?, Resolution) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                do {
                    try Task.checkCancellation()
                    try start()
                } catch {
                    self.continuation = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    @discardableResult
    func resolve(_ resolution: Resolution, error: NSError? = nil) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(returning: (error, resolution))
        return true
    }

    private func cancel() {
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
}

#if os(iOS)
/// Resumes once with the first of an iOS answer and its deadline.
private nonisolated final class DeviceNetworkQueryGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var isResolved = false

    func install(_ continuation: CheckedContinuation<Value, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func resolve(_ value: Value) {
        var continuationToResume: CheckedContinuation<Value, Never>?
        lock.lock()
        if !isResolved {
            isResolved = true
            continuationToResume = continuation
            continuation = nil
        }
        lock.unlock()
        continuationToResume?.resume(returning: value)
    }
}
#endif

struct DeviceTransferFreshFailure: Equatable {
    let code: String
    let message: String
}

enum DeviceTransferFreshFailurePolicy {
    static func failure(
        after initialSequence: UInt64?,
        currentSequence: UInt64?,
        code: String?,
        message: String?
    ) -> DeviceTransferFreshFailure? {
        guard let currentSequence,
              currentSequence != 0,
              currentSequence != initialSequence,
              let code,
              !code.isEmpty else { return nil }
        return DeviceTransferFreshFailure(
            code: code,
            message: message.flatMap { $0.isEmpty ? nil : $0 } ?? code
        )
    }
}

/// A reboot can finish between two polls. Request a fresh status on the
/// replacement link, never comparing revision numbers across connections.
@MainActor
struct FirmwareReconnectProbe {
    let deviceID: String
    let originalEpoch: UInt64
    private var baseline: (epoch: UInt64, revision: UInt64)?

    init(deviceID: String, originalEpoch: UInt64) {
        self.deviceID = deviceID
        self.originalEpoch = originalEpoch
    }

    mutating func request(on ble: BLEManager, maintenance: Bool) {
        let epoch = ble.transferConnectionEpoch
        guard epoch != originalEpoch, ble.isNavigationReady,
              ble.connectedDeviceID == deviceID else { return }
        let revision = ble.deviceTransferStatusRevision
        if ble.requestDeviceTransferStatus(forMaintenanceReconnect: maintenance),
           baseline?.epoch != epoch {
            // A reply delayed past one polling interval still belongs to
            // the first accepted request on this connection.
            baseline = (epoch, revision)
        }
    }

    func hasFreshStatus(on ble: BLEManager) -> Bool {
        guard let baseline else { return false }
        return ble.isNavigationReady && ble.connectedDeviceID == deviceID &&
            ble.transferConnectionEpoch == baseline.epoch &&
            ble.deviceTransferStatusRevision != baseline.revision
    }
}

@MainActor
final class DeviceTransferManager {
    weak var diagnosticsRecorder: (any RideDiagnosticsEventSink)?
    private var joinedAccessPointSSID: String?
    private var operationLease: DeviceOperationCoordinator.Lease?
    private var cleanupTask: Task<Bool, Never>?
    // Shared by every manager because they share one coordinator: two
    // recover() calls side by side would each read the other's clear as busy.
    // Explicit operations wait for a passive confirmation in flight, and a
    // passive one never starts while any explicit operation is beginning.
    private static var passiveCleanupTask: Task<Bool, Never>?
    private static var explicitOperationsStarting = 0
    private var mapCleanupObserver: AnyCancellable?
    private var passiveCleanupAttempts: (epoch: UInt64, count: Int) = (0, 0)
    /// Called with the recorded device ID once a stranded map transport is
    /// confirmed idle, so the journal owner can mark its cleanup complete.
    var onMapTransportCleanupResolved: (@MainActor (String) -> Void)?
    private var remoteAcceptancePossible = false
    private var firmwareMaintenancePrepared = false
    private var authorizationToken: String?
    private var authorizationGeneration: UInt32?
    /// When the current entry was requested, for timing evidence only.
    private var transferRequestedAt: TimeInterval?
    private var debugStatusObserver: AnyCancellable?
    private var debugStatusPoll: Task<Void, Never>?

    private let coordinator: DeviceOperationCoordinator

    init(coordinator: DeviceOperationCoordinator? = nil) {
        self.coordinator = coordinator ?? .shared
    }

    static func retainNetworkClaim(operationLeaseID: UUID) -> UUID? {
        DeviceOperationCoordinator.shared.retain(operationID: operationLeaseID)
    }

    static func restoreNetworkClaim(operationLeaseID: UUID, deviceID: String, ssid: String?) -> UUID? {
        let coordinator = DeviceOperationCoordinator.shared
        coordinator.removeConfiguration = { Self.removeAccessoryNetworkConfiguration(ssid: $0) }
        return coordinator.restoreClaim(operationID: operationLeaseID, deviceID: deviceID, network: ssid)
    }

    static func releaseNetworkClaim(_ claim: UUID) {
        DeviceOperationCoordinator.shared.release(claim)
    }

    private func beginOperation(mode: DeviceTransferSession.Mode, bleManager: BLEManager) async throws {
        Self.explicitOperationsStarting += 1
        defer { Self.explicitOperationsStarting -= 1 }
        // Let a passive cleanup confirmation finish first: a second recover()
        // beside it would see its clear as busy. Its outcome is in the coordinator.
        if let passiveCleanupTask = Self.passiveCleanupTask { _ = await passiveCleanupTask.value }
        guard !coordinator.hasPendingApply else { throw DeviceOperationCoordinator.Failure.wifiPending }
        guard operationLease == nil, cleanupTask == nil, let deviceID = bleManager.connectedDeviceID,
              bleManager.isNavigationReady else {
            throw DeviceOperationCoordinator.Failure.busy
        }
        coordinator.removeConfiguration = { ssid in
            Self.removeAccessoryNetworkConfiguration(ssid: ssid)
        }
        // Recovery never sends an unbound exit. Only a fresh authenticated empty
        // status from the recorded device can resolve an interrupted cleanup.
        if coordinator.unresolved != nil, coordinator.lease == nil {
            let recovered = try await coordinator.recover(
                deviceID: deviceID,
                connectionEpoch: bleManager.transferConnectionEpoch,
                status: { Self.recoveryStatus(bleManager) },
                requestStatus: { bleManager.requestDeviceTransferStatus() }
            )
            if let recovered {
                operationLease = recovered
                authorizationToken = bleManager.deviceTransferSessionToken
                authorizationGeneration = bleManager.deviceTransferGeneration
                remoteAcceptancePossible = true
                guard await cleanupOperation(bleManager: bleManager) else {
                    throw DeviceOperationCoordinator.Failure.cleanupUnresolved
                }
            }
        }
        guard bleManager.deviceTransferMode.isEmpty else {
            throw DeviceOperationCoordinator.Failure.busy
        }
        operationLease = try coordinator.acquire(deviceID: deviceID, mode: mode.rawValue,
                                                 epoch: bleManager.transferConnectionEpoch)
        remoteAcceptancePossible = false
        authorizationToken = nil
        authorizationGeneration = nil
    }

    private static func authorizationDigest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func recoveryStatus(_ bleManager: BLEManager) -> DeviceOperationCoordinator.RecoveryStatus {
        .init(deviceID: bleManager.connectedDeviceID,
              connectionEpoch: bleManager.transferConnectionEpoch,
              ready: bleManager.isNavigationReady,
              revision: bleManager.deviceTransferStatusRevision,
              mode: bleManager.deviceTransferMode,
              tokenDigest: bleManager.deviceTransferSessionToken.flatMap {
                  $0.isEmpty ? nil : Self.authorizationDigest($0)
              },
              transferGeneration: bleManager.deviceTransferGeneration)
    }

    private func ownsConnection(_ bleManager: BLEManager) -> Bool {
        guard let lease = operationLease, coordinator.owns(lease) else { return false }
        return bleManager.isNavigationReady && bleManager.connectedDeviceID == lease.deviceID &&
            bleManager.transferConnectionEpoch == lease.connectionEpoch
    }

    /// Rebinds the operation lease to the link that replaced a lost one, once
    /// that link shows the same device and the same authorized session. Waits
    /// only as long as the firmware keeps the session, counted from the link
    /// loss itself (not from this call, which may come long after it); a
    /// different device, a different session or the window passing leaves
    /// the lease as it is, so the caller's stale-owner handling runs unchanged.
    private static func linkObservation(
        _ bleManager: BLEManager
    ) -> DeviceTransferLinkRebindPolicy.Link {
        DeviceTransferLinkRebindPolicy.Link(
            navigationReady: bleManager.isNavigationReady,
            deviceID: bleManager.connectedDeviceID,
            connectionEpoch: bleManager.transferConnectionEpoch,
            statusRevision: bleManager.deviceTransferStatusRevision,
            mode: bleManager.deviceTransferMode,
            sessionToken: bleManager.deviceTransferSessionToken,
            transferGeneration: bleManager.deviceTransferGeneration
        )
    }

    private enum LinkRebindOutcome {
        case owned
        case rebound
        /// The replacing link does not carry the lease's session. `remoteCleared`
        /// is true only when a status that this wait itself requested on the
        /// replacing link came back showing no session at all: the device has
        /// ended the session (a completed download exits over HTTP before the
        /// BLE cleanup), so there is nothing left to exit. A status that was
        /// already there, or that belongs to another link, never counts.
        case stale(remoteCleared: Bool)
        case expired
    }

    private func rebindAfterLinkLoss(bleManager: BLEManager) async -> LinkRebindOutcome {
        guard let lease = operationLease, coordinator.owns(lease),
              lease.connectionEpoch != bleManager.transferConnectionEpoch else {
            return ownsConnection(bleManager) ? .owned : .stale(remoteCleared: false)
        }
        let mode = DeviceTransferSession.Mode(rawValue: lease.mode) ?? .diagnostics
        let started = ProcessInfo.processInfo.systemUptime
        // The loss is the manager's only anchor; without one observed, this
        // call is the earliest it can have happened.
        let lossUptime = bleManager.transportLinkLostUptime ?? started
        var lastStatusRequest: TimeInterval?
        // The link and status revision at which this wait asked for a status:
        // only a status that advanced past it on that same link is an answer.
        var statusRequest: (epoch: UInt64, revision: UInt64)?
        while true {
            let link = Self.linkObservation(bleManager)
            let now = ProcessInfo.processInfo.systemUptime
            let elapsedMs = String(Int((now - lossUptime) * 1_000))
            if let request = statusRequest, request.epoch != link.connectionEpoch {
                statusRequest = nil
            }
            let answeredOwnRequest = statusRequest.map {
                link.statusRevision != $0.revision
            } ?? false
            switch DeviceTransferLinkRebindPolicy.decision(
                leaseDeviceID: lease.deviceID,
                leaseMode: lease.mode,
                leaseEpoch: lease.connectionEpoch,
                authorizedToken: authorizationToken,
                authorizedGeneration: authorizationGeneration,
                link: link
            ) {
            case .keep:
                return ownsConnection(bleManager) ? .owned : .stale(remoteCleared: false)
            case .rebind:
                do {
                    operationLease = try coordinator.rebindAfterLinkLoss(
                        lease,
                        epoch: link.connectionEpoch
                    )
                } catch {
                    record(mode: mode, event: "ble_link_grace",
                           fields: ["phase": "stale", "durationMs": elapsedMs])
                    return .stale(remoteCleared: false)
                }
                record(mode: mode, event: "ble_link_grace",
                       fields: ["phase": "rebound", "durationMs": elapsedMs])
                return .rebound
            case .stale:
                let remoteCleared = answeredOwnRequest &&
                    DeviceTransferLinkRebindPolicy.remoteCleared(
                        leaseDeviceID: lease.deviceID,
                        link: link
                    )
                record(mode: mode, event: "ble_link_grace",
                       fields: ["phase": remoteCleared ? "cleared" : "stale",
                                "durationMs": elapsedMs])
                return .stale(remoteCleared: remoteCleared)
            case .wait:
                if DeviceTransferLinkRebindPolicy.expired(
                    now: now,
                    lossUptime: lossUptime,
                    lastConnectUptime: bleManager.transportLinkConnectedUptime
                ) {
                    record(mode: mode, event: "ble_link_grace",
                           fields: ["phase": "expired", "durationMs": elapsedMs])
                    return .expired
                }
                // The replacing link starts without a status; ask for one.
                if link.navigationReady, link.deviceID == lease.deviceID,
                   link.statusRevision == 0,
                   DeviceTransferLinkRebindPolicy.shouldRequestStatus(
                       now: now, lastRequest: lastStatusRequest
                   ) {
                    if bleManager.requestDeviceTransferStatus() {
                        statusRequest = (link.connectionEpoch, link.statusRevision)
                    }
                    lastStatusRequest = now
                }
                try? await Task.sleep(
                    nanoseconds:
                        DeviceTransferLinkRebindPolicy.observationIntervalNanoseconds
                )
            }
        }
    }

    private func cleanupOperation(bleManager: BLEManager) async -> Bool {
        if let cleanupTask { return await cleanupTask.value }
        guard let lease = operationLease else { return coordinator.isCleanupComplete }
        if !remoteAcceptancePossible {
            coordinator.finish(lease, remoteClear: true)
            operationLease = nil
            stopDebugStatusObservation()
            return coordinator.isCleanupComplete
        }
        // Unstructured task deliberately does not inherit cancellation. Keep the
        // root claim until the bounded remote-clear attempt has completed.
        let cleanup = DeviceOperationCleanupTask.start {
            var clear = false
            // The link that authorized this session may have been replaced
            // since: the firmware keeps the session through a bounded link
            // loss and adopts the owner's next link. Send the exit over that
            // link when it shows the same session instead of stranding the
            // cleanup as a stale owner.
            if !self.ownsConnection(bleManager) {
                // A completed download exits over HTTP before this BLE
                // cleanup runs; when the link was replaced meanwhile and a
                // status the rebind itself requested on the new link shows no
                // session, the device has ended it and the cleanup is complete
                // without an exit over the new link. A status that merely sat
                // there does not count: a successor must confirm fresh idle
                // status through the recovery path.
                if case .stale(remoteCleared: true) =
                    await self.rebindAfterLinkLoss(bleManager: bleManager) {
                    clear = true
                }
            }
            let lease = self.operationLease ?? lease
            let alreadyClear = self.authorizationToken != nil &&
                bleManager.deviceTransferMode.isEmpty &&
                bleManager.deviceTransferSessionToken?.isEmpty != false
            let sameAuthorization =
                (self.authorizationToken == nil || bleManager.deviceTransferSessionToken == self.authorizationToken) &&
                (self.authorizationGeneration == nil || bleManager.deviceTransferGeneration == self.authorizationGeneration) &&
                (bleManager.deviceTransferMode.isEmpty || bleManager.deviceTransferMode == lease.mode)
            if self.ownsConnection(bleManager), alreadyClear || sameAuthorization {
                let revision = bleManager.deviceTransferStatusRevision
                // HTTP diagnostics exit and firmware automatic map exit can
                // clear the token before BLE cleanup runs. Confirm fresh empty
                // status without issuing a stale exit to a successor session.
                let commandSent = alreadyClear
                    ? bleManager.requestDeviceTransferStatus()
                    : bleManager.requestDeviceTransferExit()
                if commandSent {
                    _ = await bleManager.waitForNavigationWritesToDrain(timeoutSeconds: 2)
                    for attempt in 0..<DeviceTransferHandshakePolicy.remoteDebugExitAttemptCount {
                        guard self.operationLease == lease, self.ownsConnection(bleManager) else { break }
                        if bleManager.deviceTransferStatusRevision != revision,
                           bleManager.deviceTransferMode.isEmpty,
                           bleManager.deviceTransferSessionToken?.isEmpty != false {
                            clear = true
                            break
                        }
                        if DeviceTransferHandshakePolicy.shouldRequestStatus(attempt: attempt) {
                            _ = bleManager.requestDeviceTransferStatus()
                        }
                        try? await Task.sleep(nanoseconds: DeviceTransferHandshakePolicy.retryIntervalNanoseconds)
                    }
                }
            }
            self.coordinator.finish(lease, remoteClear: clear)
            if self.operationLease == lease {
                self.operationLease = nil
            }
            // A late/chunked empty status can arrive after the exit window.
            // Reconfirm it instead of stranding the saved cleanup record. Never
            // adopt another operation or carry this automatic retry across a link.
            if !clear, lease.mode == DeviceTransferSession.Mode.debug.rawValue,
               self.coordinator.lease == nil,
               self.coordinator.unresolved == lease,
               bleManager.isNavigationReady,
               bleManager.connectedDeviceID == lease.deviceID,
               bleManager.transferConnectionEpoch == lease.connectionEpoch {
                do {
                    let recovered = try await self.coordinator.recover(
                        deviceID: lease.deviceID,
                        connectionEpoch: lease.connectionEpoch,
                        status: { Self.recoveryStatus(bleManager) },
                        requestStatus: { bleManager.requestDeviceTransferStatus() }
                    )
                    if let recovered {
                        // An exact still-active owner remains retryable; the
                        // model observer can also reconcile a subsequent exit.
                        self.operationLease = recovered
                        self.authorizationToken = bleManager.deviceTransferSessionToken
                        self.authorizationGeneration = bleManager.deviceTransferGeneration
                        self.observeDebugStatus(bleManager: bleManager)
                    } else {
                        clear = true
                    }
                } catch { /* Keep unresolved ownership quarantined. */ }
            }
            if self.operationLease == nil { self.stopDebugStatusObservation() }
            // Firmware refuses a map exit while it finalizes an install, then
            // leaves transfer mode by itself; confirm that later, passively.
            if !clear, lease.mode == DeviceTransferSession.Mode.map.rawValue,
               self.coordinator.lease == nil, self.coordinator.unresolved == lease {
                self.observeUnresolvedMapCleanup(bleManager: bleManager)
            }
            return clear && self.coordinator.isCleanupComplete
        }
        cleanupTask = cleanup
        let result = await cleanup.value
        cleanupTask = nil
        return result
    }

    // Finalize intentionally reboots OTA. Never send an exit to its successor
    // connection; release local ownership and reconcile fresh postboot status.
    func releaseFirmwareAfterReboot(bleManager: BLEManager) {
        guard let lease = operationLease else { return }
        let clear = bleManager.isNavigationReady && bleManager.connectedDeviceID == lease.deviceID &&
            bleManager.deviceTransferMode.isEmpty && bleManager.deviceTransferSessionToken?.isEmpty != false
        coordinator.finish(lease, remoteClear: clear)
        operationLease = nil
    }


    private func record(
        mode: DeviceTransferSession.Mode,
        event: String,
        fields: [String: String] = [:]
    ) {
        if event == "transfer_requested" {
            transferRequestedAt = ProcessInfo.processInfo.systemUptime
        }
        var fields = fields
        fields["mode"] = mode.rawValue
        if let operationLease, fields["operationId"] == nil {
            fields["operationId"] = operationLease.id.uuidString.lowercased()
        }
        diagnosticsRecorder?.record(
            category: .transfer,
            event: event,
            fields: fields
        )
    }

    private var millisecondsSinceTransferRequest: String? {
        transferRequestedAt.map {
            String(Int((ProcessInfo.processInfo.systemUptime - $0) * 1_000))
        }
    }

    private func secureSession(
        mode: DeviceTransferSession.Mode,
        bleManager: BLEManager
    ) throws -> DeviceTransferSession? {
        if operationLease != nil && !ownsConnection(bleManager) { throw DeviceOperationCoordinator.Failure.staleOwner }
        guard bleManager.deviceTransferMode == mode.rawValue,
              let baseURL = bleManager.deviceTransferBaseURL,
              let rawToken = bleManager.deviceTransferSessionToken,
              let token = DeviceTransferSecurityPolicy
                .normalizedTransferToken(rawToken) else {
            return nil
        }
        guard let certificateSHA256 =
                bleManager.deviceTransferTLSCertificateSHA256,
              DeviceTransferSecurityPolicy.validate(
                baseURL: baseURL,
                certificateSHA256: certificateSHA256,
                identityVersion: bleManager.deviceTransferTLSIdentityVersion,
                transferGeneration: bleManager.deviceTransferGeneration,
                secureTransferV1: bleManager.supportsSecureDeviceTransferV1
              ) else {
            throw DeviceTransferSecurityError.secureTransferRequired
        }
        if mode == .map {
            guard bleManager.supportsSignedMapStreamV1,
                  bleManager.deviceTransferLegacyArchivePolicy == "disabled" else {
                throw DeviceTransferSecurityError.signedMapStreamRequired
            }
        }
        let transport = bleManager.deviceTransferNetworkTransport
        let accessPointSSID = bleManager.deviceTransferAccessPointSSID
        let passphrase = bleManager.deviceTransferAccessPointPassphrase
        if transport == "hotspot" {
            guard accessPointSSID?.isEmpty == false,
                  let passphrase,
                  (8...63).contains(passphrase.utf8.count) else {
                throw DeviceTransferSecurityError.secureTransferRequired
            }
        }
        authorizationToken = token
        authorizationGeneration = bleManager.deviceTransferGeneration
        if let operationLease {
            coordinator.recordAuthorization(operationLease, digest: Self.authorizationDigest(token),
                                            generation: bleManager.deviceTransferGeneration)
        }
        return DeviceTransferSession(
            mode: mode,
            baseURL: baseURL,
            accessPointSSID: accessPointSSID,
            accessPointPassphrase: passphrase,
            sessionToken: token,
            networkTransport: transport,
            networkSSID: bleManager.deviceTransferNetworkSSID,
            hotspotFallback: bleManager.deviceTransferUsedHotspotFallback,
            hotspotFallbackReason:
                bleManager.deviceTransferHotspotFallbackReason,
            tlsCertificateSHA256: certificateSHA256,
            tlsIdentityVersion: bleManager.deviceTransferTLSIdentityVersion,
            transferGeneration: bleManager.deviceTransferGeneration,
            secureTransferV1: bleManager.supportsSecureDeviceTransferV1,
            signedMapStreamV1: bleManager.supportsSignedMapStreamV1,
            legacyArchivePolicy:
                bleManager.deviceTransferLegacyArchivePolicy ?? ""
        )
    }

    /// Resume query/control for a persisted map operation without exiting its
    /// unresolved commit. A fresh authenticated session identity is mandatory.
    func resumeMapTransfer(
        bleManager: BLEManager,
        verifiedPrecommitRecovery: Bool = false,
        recoveryDeviceID: String? = nil,
        recoveryConnectionEpoch: UInt64? = nil,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession {
        // As in beginOperation, a passive cleanup confirmation finishes first.
        Self.explicitOperationsStarting += 1
        defer { Self.explicitOperationsStarting -= 1 }
        if let passiveCleanupTask = Self.passiveCleanupTask { _ = await passiveCleanupTask.value }
        guard cleanupTask == nil, bleManager.isNavigationReady,
              let deviceID = bleManager.connectedDeviceID else {
            throw DeviceOperationCoordinator.Failure.busy
        }
        if verifiedPrecommitRecovery {
            guard recoveryDeviceID == deviceID,
                  recoveryConnectionEpoch == bleManager.transferConnectionEpoch else {
                throw DeviceOperationCoordinator.Failure.staleOwner
            }
        }
        if operationLease == nil, coordinator.unresolved == nil, coordinator.lease == nil {
            return try await enterMapTransfer(bleManager: bleManager, expectedDeviceID: deviceID,
                                              expectedConnectionEpoch: bleManager.transferConnectionEpoch, status: status)
        }
        guard let stored = coordinator.unresolved, stored.deviceID == deviceID,
              stored.mode == DeviceTransferSession.Mode.map.rawValue,
              operationLease == nil || operationLease?.id == stored.id else {
            throw DeviceOperationCoordinator.Failure.staleOwner
        }
        let epoch = bleManager.transferConnectionEpoch
        let revision = bleManager.deviceTransferStatusRevision
        guard bleManager.requestDeviceTransferStatus() else {
            throw OfflineMapPlatformError.transferCommandNotSent
        }
        for attempt in 0..<DeviceTransferHandshakePolicy.attemptCount {
            try Task.checkCancellation()
            guard bleManager.isNavigationReady, bleManager.connectedDeviceID == deviceID,
                  bleManager.transferConnectionEpoch == epoch else {
                throw DeviceOperationCoordinator.Failure.staleOwner
            }
            if verifiedPrecommitRecovery,
               recoveryDeviceID == deviceID, recoveryConnectionEpoch == epoch,
               bleManager.deviceTransferStatusRevision != revision,
               bleManager.deviceTransferMode.isEmpty,
               bleManager.deviceTransferSessionToken?.isEmpty != false {
                coordinator.removeConfiguration = { Self.removeAccessoryNetworkConfiguration(ssid: $0) }
                try coordinator.retireStoppedMapForPrecommitRecovery(deviceID: deviceID,
                                                                    currentOwner: operationLease)
                operationLease = nil
                authorizationToken = nil
                authorizationGeneration = nil
                remoteAcceptancePossible = false
                // Only the transport lease changes. The caller retains the
                // original durable operation ID and prepares no new artifact.
                return try await enterMapTransfer(bleManager: bleManager, expectedDeviceID: deviceID,
                                                  expectedConnectionEpoch: epoch, status: status)
            }
            if bleManager.deviceTransferStatusRevision != revision,
               bleManager.deviceTransferMode == stored.mode,
               coordinator.transferGeneration == bleManager.deviceTransferGeneration,
               let token = bleManager.deviceTransferSessionToken,
               coordinator.tokenDigest == Self.authorizationDigest(token) {
                operationLease = try coordinator.resumeMapRoot(deviceID: deviceID, epoch: epoch,
                                                               currentOwner: operationLease)
                guard var session = try secureSession(mode: .map, bleManager: bleManager) else {
                    throw OfflineMapPlatformError.missingTransferBaseURL
                }
                remoteAcceptancePossible = true
                session.operationLeaseID = operationLease?.id
                try await joinDeviceNetworkIfNeeded(session: session, statusPath: "map-transfer/status", status: status)
                return session
            }
            if DeviceTransferHandshakePolicy.shouldRequestStatus(attempt: attempt) {
                _ = bleManager.requestDeviceTransferStatus()
            }
            try await Task.sleep(nanoseconds: DeviceTransferHandshakePolicy.retryIntervalNanoseconds)
        }
        throw DeviceOperationCoordinator.Failure.cleanupUnresolved
    }

    func enterMapTransfer(
        bleManager: BLEManager,
        expectedDeviceID: String? = nil,
        expectedConnectionEpoch: UInt64? = nil,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession {
        try await beginOperation(mode: .map, bleManager: bleManager)
        do {
            guard (expectedDeviceID == nil || operationLease?.deviceID == expectedDeviceID),
                  (expectedConnectionEpoch == nil || operationLease?.connectionEpoch == expectedConnectionEpoch) else {
                throw DeviceOperationCoordinator.Failure.staleOwner
            }
            try Task.checkCancellation()
            var session = try await performEnterMapTransfer(bleManager: bleManager, status: status)
            try Task.checkCancellation()
            guard ownsConnection(bleManager) else { throw DeviceOperationCoordinator.Failure.staleOwner }
            session.operationLeaseID = operationLease?.id
            return session
        } catch {
            _ = await cleanupOperation(bleManager: bleManager)
            throw error
        }
    }

    private func performEnterMapTransfer(
        bleManager: BLEManager,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession {
        record(mode: .map, event: "transfer_requested")
        status(DeviceNetworkJoinPolicy.preparingText)
        guard bleManager.isNavigationReady else {
            throw OfflineMapPlatformError.missingTransferBaseURL
        }
        let initialDeviceTransferStatusRevision =
            bleManager.deviceTransferStatusRevision
        let initialSessionReadyRevision =
            bleManager.deviceTransferSessionReadyRevision
        let initialDeviceTransferErrorSequence =
            bleManager.deviceTransferLastErrorSequence
        // Each link starts without a status, so its first one may carry the
        // device's retained error and must not be read as a fresh rejection.
        let knowsRetainedError = initialDeviceTransferStatusRevision != 0

        // DTRN enter is the authoritative handshake: current firmware applies
        // map mode and publishes the compact DRDY session message, then the
        // token-bearing DSTS response, from this one command. Do not wait for
        // the shared navigation queue to become empty; unrelated GPS/settings
        // traffic may remain queued even after the transfer command has been
        // delivered.
        guard bleManager.requestDeviceTransferMode(.map) else {
            throw OfflineMapPlatformError.transferCommandNotSent
        }

        remoteAcceptancePossible = true
        let readySession: DeviceTransferSession? = try await MapTransferStartupPolicy.waitForSession(
            clock: { ProcessInfo.processInfo.systemUptime },
            sleep: { try await Task.sleep(nanoseconds: $0) },
            session: {
                if self.operationLease != nil && !self.ownsConnection(bleManager) {
                    throw DeviceOperationCoordinator.Failure.staleOwner
                }
                guard bleManager.deviceTransferSessionReadyRevision != initialSessionReadyRevision ||
                        bleManager.deviceTransferStatusRevision != initialDeviceTransferStatusRevision else {
                    return nil
                }
                if let session = try self.secureSession(mode: .map, bleManager: bleManager) {
                    return session
                }
                // Outside an active mode, firmware records a new transfer error
                // only when an entry fails. A new one before map mode starts is
                // final; surface it now instead of after the 30 s window.
                if knowsRetainedError,
                   bleManager.deviceTransferMode != "map",
                   let rejection = self.currentMapTransferRejection(
                       after: initialDeviceTransferErrorSequence, bleManager: bleManager
                   ) {
                    self.recordMapTransferStatusProbe(
                        result: "startup_rejected", includeCurrentError: true, bleManager: bleManager
                    )
                    throw rejection
                }
                return nil
            },
            requestStatus: { _ = bleManager.requestDeviceTransferStatus() }
        )
        if let session = readySession {
            record(mode: .map, event: "session_ready", fields: [
                "generation": String(session.transferGeneration),
                "origin": bleManager.deviceTransferSessionReadyRevision != initialSessionReadyRevision
                    ? "compact" : "full_status",
                "durationMs": millisecondsSinceTransferRequest ?? "0",
            ])
            do {
                try await joinDeviceNetworkIfNeeded(
                    session: session, statusPath: "map-transfer/status", status: status
                )
            } catch {
                let freshDeviceError = await freshMapTransferRejection(
                    after: initialDeviceTransferErrorSequence,
                    networkError: error, bleManager: bleManager
                )
                throw freshDeviceError ?? error
            }
            record(mode: .map, event: "transfer_ready", fields: [
                "networkTransport": session.networkTransport ?? "unknown",
                "fallback": String(session.hotspotFallback),
            ])
            return session
        }
        recordMapTransferStatusProbe(
            result: bleManager.deviceTransferStatusRevision == initialDeviceTransferStatusRevision
                ? "startup_no_fresh_status"
                : bleManager.deviceTransferMode != "map" ? "startup_mode_missing"
                : bleManager.deviceTransferBaseURL == nil ? "startup_endpoint_missing"
                : "startup_token_missing",
            bleManager: bleManager
        )
        // The device retains its last transfer error for diagnostics, so only
        // surface it after the full readiness window. A successful session
        // always wins over a stale error from an earlier transfer.
        if bleManager.deviceTransferStatusRevision !=
               initialDeviceTransferStatusRevision,
           let errorCode = bleManager.deviceTransferLastErrorCode,
           !errorCode.isEmpty {
            if errorCode == "sd_unavailable" {
                throw OfflineMapPlatformError.deviceSDCardUnavailable
            }
            let message = bleManager.deviceTransferLastErrorMessage
                .flatMap { $0.isEmpty ? nil : $0 } ?? errorCode
            throw OfflineMapPlatformError.deviceMapTransferRejected(message)
        }
        throw OfflineMapPlatformError.missingTransferBaseURL
    }

    private func freshMapTransferRejection(
        after initialErrorSequence: UInt64?,
        networkError: Error,
        bleManager: BLEManager
    ) async -> OfflineMapPlatformError? {
        guard let platformError = networkError as? OfflineMapPlatformError,
              case .transferServerProbeFailed = platformError
        else { return nil }

        if let rejection = currentMapTransferRejection(
            after: initialErrorSequence,
            bleManager: bleManager
        ) {
            recordMapTransferStatusProbe(
                result: "fresh_error",
                includeCurrentError: true,
                bleManager: bleManager
            )
            return rejection
        }

        let initialStatusRevision = bleManager.deviceTransferStatusRevision
        guard bleManager.requestDeviceTransferStatus() else {
            recordMapTransferStatusProbe(
                result: "request_not_queued",
                bleManager: bleManager
            )
            return nil
        }
        var observedStatusResponse = false
        for _ in 0..<8 {
            if Task.isCancelled { return nil }
            try? await Task.sleep(
                nanoseconds:
                    DeviceTransferHandshakePolicy.retryIntervalNanoseconds
            )
            if bleManager.deviceTransferStatusRevision !=
                    initialStatusRevision,
               let rejection = currentMapTransferRejection(
                    after: initialErrorSequence,
                    bleManager: bleManager
               ) {
                recordMapTransferStatusProbe(
                    result: "fresh_error",
                    includeCurrentError: true,
                    bleManager: bleManager
                )
                return rejection
            }
            observedStatusResponse =
                observedStatusResponse ||
                bleManager.deviceTransferStatusRevision != initialStatusRevision
        }
        recordMapTransferStatusProbe(
            result: observedStatusResponse ? "no_fresh_error" : "no_response",
            bleManager: bleManager
        )
        return nil
    }

    private func recordMapTransferStatusProbe(
        result: String,
        includeCurrentError: Bool = false,
        bleManager: BLEManager
    ) {
        var fields = ["result": result]
        if includeCurrentError {
            if let code = bleManager.deviceTransferLastErrorCode, !code.isEmpty {
                fields["code"] = code
            }
            if let sequence = bleManager.deviceTransferLastErrorSequence {
                fields["sequence"] = String(sequence)
            }
        }
        record(mode: .map, event: "device_status_probe", fields: fields)
    }

    private func currentMapTransferRejection(
        after initialErrorSequence: UInt64?,
        bleManager: BLEManager
    ) -> OfflineMapPlatformError? {
        guard let failure = DeviceTransferFreshFailurePolicy.failure(
            after: initialErrorSequence,
            currentSequence: bleManager.deviceTransferLastErrorSequence,
            code: bleManager.deviceTransferLastErrorCode,
            message: bleManager.deviceTransferLastErrorMessage
        ) else { return nil }
        if failure.code == "sd_unavailable" {
            return .deviceSDCardUnavailable
        }
        if failure.code.hasPrefix("wifi_") {
            let message: String
            switch failure.code {
            case "wifi_owner_create": message = String(localized: "device memory could not start. The map is still on your iPhone. Restart your Bicino before retrying.")
            case "wifi_owner_dispatch": message = String(localized: "device transfer service could not start. The map is still on your iPhone. Restart your Bicino before retrying.")
            case "wifi_memory": message = String(localized: "device memory could not start. The map is still on your iPhone. Restart your Bicino before retrying.")
            case "wifi_mode": message = String(localized: "Wi-Fi mode could not start. The map is still on your iPhone. Restart your Bicino before retrying.")
            case "wifi_ram_storage": message = String(localized: "Wi-Fi configuration could not start. The map is still on your iPhone. Restart your Bicino before retrying.")
            case "wifi_softap": message = String(localized: "device hotspot could not start. The map is still on your iPhone. Restart your Bicino before retrying.")
            default: message = String(localized: "Wi-Fi could not start. The map is still on your iPhone. Restart your Bicino before retrying.")
            }
            return .deviceMapTransferRejected(message)
        }
        return .deviceMapTransferRejected(failure.message)
    }

    @discardableResult
    func exitMapTransfer(bleManager: BLEManager) async -> Bool {
        await cleanupOperation(bleManager: bleManager)
    }

    /// Confirms, without sending an exit, that a map transport stranded by an
    /// expired exit window has ended: the recorded device on a ready link must
    /// answer a new request with a fresh authenticated idle status. An active
    /// session, recorded or unrelated, is never adopted or exited; the next
    /// explicit operation's bound exit handles it.
    func reconcileUnresolvedMapCleanup(bleManager: BLEManager) async -> Bool {
        if let passiveCleanupTask = Self.passiveCleanupTask { return await passiveCleanupTask.value }
        guard Self.explicitOperationsStarting == 0, operationLease == nil, cleanupTask == nil,
              coordinator.lease == nil else { return false }
        guard let stored = coordinator.unresolved else { return coordinator.isCleanupComplete }
        guard stored.mode == DeviceTransferSession.Mode.map.rawValue,
              bleManager.isNavigationReady,
              let deviceID = bleManager.connectedDeviceID, deviceID == stored.deviceID,
              bleManager.deviceTransferMode.isEmpty,
              bleManager.deviceTransferSessionToken?.isEmpty != false else { return false }
        // Bounded per link so repeated idle snapshots cannot flood BLE.
        let epoch = bleManager.transferConnectionEpoch
        let attempts = passiveCleanupAttempts.epoch == epoch ? passiveCleanupAttempts.count : 0
        guard attempts < 3 else { return false }
        passiveCleanupAttempts = (epoch, attempts + 1)
        coordinator.removeConfiguration = { Self.removeAccessoryNetworkConfiguration(ssid: $0) }
        let task = Task { @MainActor () -> Bool in
            do {
                _ = try await self.coordinator.recover(
                    deviceID: deviceID,
                    connectionEpoch: epoch,
                    status: { Self.recoveryStatus(bleManager) },
                    requestStatus: { bleManager.requestDeviceTransferStatus() },
                    adoptActive: false
                )
                return self.coordinator.isCleanupComplete
            } catch {
                return false
            }
        }
        Self.passiveCleanupTask = task
        let result = await task.value
        Self.passiveCleanupTask = nil
        if result {
            mapCleanupObserver = nil
            onMapTransportCleanupResolved?(deviceID)
        }
        return result
    }

    /// Model-owned like observeDebugStatus, but without polling: the firmware's
    /// automatic exit and every reconnect publish fresh status by themselves.
    private func observeUnresolvedMapCleanup(bleManager: BLEManager) {
        mapCleanupObserver = bleManager.$deviceTransferStatusRevision
            .combineLatest(bleManager.$isNavigationReady)
            .sink { [weak self, weak bleManager] _ in
                Task { @MainActor [weak self, weak bleManager] in
                    guard let self, let bleManager else { return }
                    guard self.coordinator.unresolved?.mode == DeviceTransferSession.Mode.map.rawValue else {
                        self.mapCleanupObserver = nil
                        return
                    }
                    _ = await self.reconcileUnresolvedMapCleanup(bleManager: bleManager)
                }
            }
    }

    func enterFirmwareTransfer(
        bleManager: BLEManager,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession {
        if firmwareMaintenancePrepared {
            firmwareMaintenancePrepared = false
            guard ownsConnection(bleManager) else {
                _ = await cleanupOperation(bleManager: bleManager)
                throw DeviceOperationCoordinator.Failure.staleOwner
            }
        } else {
            try await beginOperation(mode: .firmware, bleManager: bleManager)
        }
        do {
            var session = try await performEnterFirmwareTransfer(bleManager: bleManager, status: status)
            try Task.checkCancellation()
            guard ownsConnection(bleManager) else { throw DeviceOperationCoordinator.Failure.staleOwner }
            session.operationLeaseID = operationLease?.id
            return session
        } catch {
            _ = await cleanupOperation(bleManager: bleManager)
            throw error
        }
    }

    private func performEnterFirmwareTransfer(
        bleManager: BLEManager,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession {
        record(mode: .firmware, event: "transfer_requested")
        status(String(localized: "requesting firmware transfer mode"))
        guard bleManager.isNavigationReady, let expectedDeviceID = bleManager.connectedDeviceID else {
            throw FirmwareUpdateError.deviceNotReady
        }
        let initialDeviceTransferStatusRevision =
            bleManager.deviceTransferStatusRevision
        let initialDeviceTransferErrorSequence =
            bleManager.deviceTransferLastErrorSequence
        let entryEpoch = bleManager.transferConnectionEpoch
        var probe = FirmwareReconnectProbe(deviceID: expectedDeviceID, originalEpoch: entryEpoch)
        let expectedMaintenanceCorrelation: UInt32? = bleManager.firmwareMaintenanceActive
            ? bleManager.firmwareMaintenanceCorrelation : nil
        var enterWasQueued = false

        do {
            guard bleManager.requestDeviceTransferMode(.firmware) else {
                throw FirmwareUpdateError.transferCommandNotSent
            }
            enterWasQueued = true
            remoteAcceptancePossible = true

            for attempt in 0..<DeviceTransferHandshakePolicy.firmwareAttemptCount {
                guard let lease = operationLease, coordinator.owns(lease),
                      bleManager.connectedDeviceID == nil || bleManager.connectedDeviceID == expectedDeviceID else {
                    throw DeviceOperationCoordinator.Failure.staleOwner
                }
                if !bleManager.isNavigationReady {
                    guard expectedMaintenanceCorrelation != nil else {
                        throw DeviceOperationCoordinator.Failure.staleOwner
                    }
                    if attempt % 8 == 0 { bleManager.reconnectToLastDevice() }
                    try await Task.sleep(nanoseconds: DeviceTransferHandshakePolicy.firmwareRetryIntervalNanoseconds)
                    continue
                }
                guard bleManager.connectedDeviceID == expectedDeviceID else {
                    throw DeviceOperationCoordinator.Failure.staleOwner
                }
                let epoch = bleManager.transferConnectionEpoch
                if lease.connectionEpoch != epoch {
                    guard let expectedMaintenanceCorrelation, expectedMaintenanceCorrelation != 0 else {
                        throw DeviceOperationCoordinator.Failure.staleOwner
                    }
                    probe.request(on: bleManager, maintenance: true)
                    try await Task.sleep(nanoseconds: DeviceTransferHandshakePolicy.firmwareRetryIntervalNanoseconds)
                    guard probe.hasFreshStatus(on: bleManager),
                          bleManager.firmwareMaintenanceActive,
                          bleManager.firmwareMaintenanceCorrelation == expectedMaintenanceCorrelation else {
                        continue
                    }
                    operationLease = try coordinator.rebindAfterMaintenance(lease, epoch: epoch)
                }
                if epoch != entryEpoch {
                    guard bleManager.firmwareMaintenanceActive,
                          bleManager.firmwareMaintenanceCorrelation == expectedMaintenanceCorrelation else {
                        throw FirmwareUpdateError.maintenanceReconnectFailed
                    }
                }
                let hasFreshDeviceStatus = epoch == entryEpoch
                    ? bleManager.deviceTransferStatusRevision != initialDeviceTransferStatusRevision
                    : probe.hasFreshStatus(on: bleManager)
                if hasFreshDeviceStatus,
                   let session = try secureSession(
                    mode: .firmware,
                    bleManager: bleManager
                   ) {
                    try await joinDeviceNetworkIfNeeded(
                        session: session,
                        statusPath: "firmware-update/status",
                        status: status
                    )
                    record(
                        mode: .firmware,
                        event: "transfer_ready",
                        fields: [
                            "networkTransport": session.networkTransport ?? "unknown",
                            "fallback": String(session.hotspotFallback),
                        ]
                    )
                    return session
                }

                if hasFreshDeviceStatus,
                   let failure = DeviceTransferFreshFailurePolicy.failure(
                    // The error counter belongs to this maintenance boot,
                    // even when the BLE status revision starts over.
                    after: initialDeviceTransferErrorSequence,
                    currentSequence:
                        bleManager.deviceTransferLastErrorSequence,
                    code: bleManager.deviceTransferLastErrorCode,
                    message: bleManager.deviceTransferLastErrorMessage
                   ) {
                    throw FirmwareUpdateError.deviceTransferRejected(
                        code: failure.code,
                        message: failure.message
                    )
                }

                if epoch != entryEpoch {
                    probe.request(on: bleManager, maintenance: true)
                } else if DeviceTransferHandshakePolicy.shouldRequestStatus(attempt: attempt) {
                    _ = bleManager.requestDeviceTransferStatus()
                }
                try await Task.sleep(
                    nanoseconds:
                        DeviceTransferHandshakePolicy
                            .firmwareRetryIntervalNanoseconds
                )
            }
            throw FirmwareUpdateError.missingTransferSession
        } catch {
            if enterWasQueued {
                _ = await cleanupOperation(bleManager: bleManager)
            }
            record(
                mode: .firmware,
                event: "transfer_entry_failed",
                fields: ["error": String(describing: error)]
            )
            throw error
        }
    }

    func requireFirmwareMaintenanceEligibility(
        bleManager: BLEManager
    ) async throws {
        guard bleManager.isNavigationReady else {
            throw FirmwareUpdateError.deviceNotReady
        }
        let initialRevision = bleManager.deviceTransferStatusRevision
        guard bleManager.requestDeviceTransferStatus() else {
            throw FirmwareUpdateError.transferCommandNotSent
        }
        for _ in 0..<DeviceTransferHandshakePolicy.attemptCount {
            if bleManager.deviceTransferStatusRevision != initialRevision {
                guard bleManager.supportsFirmwareMaintenanceV1 else {
                    throw FirmwareUpdateError.firmwareMaintenanceUnsupported
                }
                guard bleManager.firmwareOTAEligible == true else {
                    throw FirmwareUpdateError.otaIneligible(
                        bleManager.firmwareOTAEligibilityCode ??
                            "inactive_ota_partition_missing"
                    )
                }
                return
            }
            try await Task.sleep(
                nanoseconds:
                    DeviceTransferHandshakePolicy.retryIntervalNanoseconds
            )
        }
        throw FirmwareUpdateError.firmwareMaintenanceUnsupported
    }

    enum FirmwarePreparationEvent {
        case willSend
        case notSent
        case rebootPending(UInt32)
    }

    func prepareFirmwareMaintenance(
        bleManager: BLEManager,
        expectedDeviceID: String,
        expectedConnectionEpoch: UInt64,
        progress: @MainActor (FirmwarePreparationEvent) -> Void = { _ in },
        status: @escaping @MainActor (String) -> Void
    ) async throws -> UInt32 {
        func requireRequestedConnection() throws {
            guard bleManager.isNavigationReady,
                  bleManager.connectedDeviceID == expectedDeviceID,
                  bleManager.transferConnectionEpoch == expectedConnectionEpoch else {
                throw FirmwareUpdateError.deviceNotReady
            }
        }
        try requireRequestedConnection()
        try await beginOperation(mode: .firmware, bleManager: bleManager)
        do {
            // Cleanup recovery can await. Revalidate the original intent before
            // the first command; only the correlated reboot may change epochs.
            try requireRequestedConnection()
            guard ownsConnection(bleManager) else {
                throw DeviceOperationCoordinator.Failure.staleOwner
            }
            guard !bleManager.firmwareMaintenanceActive, bleManager.firmwareMaintenanceStage == "normal" else {
                throw DeviceOperationCoordinator.Failure.busy
            }
            let result = try await performPrepareFirmwareMaintenance(
                bleManager: bleManager, expectedDeviceID: expectedDeviceID,
                progress: progress, status: status)
            guard let lease = operationLease, bleManager.isNavigationReady,
                  bleManager.connectedDeviceID == lease.deviceID,
                  bleManager.transferConnectionEpoch == result.epoch else {
                throw DeviceOperationCoordinator.Failure.staleOwner
            }
            // The specialized OTA handshake above validates the maintenance
            // correlation and exact device before permitting this epoch change.
            operationLease = try coordinator.rebindAfterMaintenance(lease, epoch: result.epoch)
            firmwareMaintenancePrepared = true
            return result.correlation
        } catch {
            _ = await cleanupOperation(bleManager: bleManager)
            throw error
        }
    }

    private func performPrepareFirmwareMaintenance(
        bleManager: BLEManager,
        expectedDeviceID: String,
        progress: @MainActor (FirmwarePreparationEvent) -> Void,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> (correlation: UInt32, epoch: UInt64) {
        guard bleManager.isNavigationReady else {
            throw FirmwareUpdateError.deviceNotReady
        }
        let initialRevision = bleManager.deviceTransferStatusRevision
        let initialErrorSequence = bleManager.deviceTransferLastErrorSequence
        status(String(localized: "requesting firmware maintenance"))
        let epoch = bleManager.transferConnectionEpoch
        progress(.willSend)
        guard bleManager.requestFirmwareMaintenancePreparation() else {
            progress(.notSent)
            throw FirmwareUpdateError.transferCommandNotSent
        }

        remoteAcceptancePossible = true
        var expectedCorrelation: UInt32?
        for attempt in 0..<DeviceTransferHandshakePolicy.attemptCount {
            if bleManager.deviceTransferStatusRevision != initialRevision {
                guard bleManager.connectedDeviceID == expectedDeviceID,
                      bleManager.transferConnectionEpoch == epoch else {
                    throw FirmwareUpdateError.maintenanceReconnectFailed
                }
                if bleManager.firmwareMaintenanceStage == "reboot_pending" {
                    expectedCorrelation =
                        bleManager.firmwareMaintenanceCorrelation
                    break
                }
                if let failure = DeviceTransferFreshFailurePolicy.failure(
                    after: initialErrorSequence,
                    currentSequence:
                        bleManager.deviceTransferLastErrorSequence,
                    code: bleManager.deviceTransferLastErrorCode,
                    message: bleManager.deviceTransferLastErrorMessage
                ) {
                    throw FirmwareUpdateError.deviceTransferRejected(
                        code: failure.code,
                        message: failure.message
                    )
                }
            }
            if DeviceTransferHandshakePolicy.shouldRequestStatus(
                attempt: attempt
            ) {
                _ = bleManager.requestDeviceTransferStatus()
            }
            try await Task.sleep(
                nanoseconds:
                    DeviceTransferHandshakePolicy.retryIntervalNanoseconds
            )
        }
        guard let expectedCorrelation, expectedCorrelation != 0 else {
            throw FirmwareUpdateError.maintenanceReconnectFailed
        }

        progress(.rebootPending(expectedCorrelation))
        status(String(localized: "waiting for firmware maintenance"))
        var probe = FirmwareReconnectProbe(deviceID: expectedDeviceID, originalEpoch: epoch)
        for attempt in 0..<120 {
            let currentEpoch = bleManager.transferConnectionEpoch
            if !bleManager.isNavigationReady {
                if attempt % 8 == 0 {
                    bleManager.reconnectToLastDevice()
                }
            } else if currentEpoch != epoch,
                      bleManager.connectedDeviceID == expectedDeviceID {
                probe.request(on: bleManager, maintenance: true)
                try await Task.sleep(nanoseconds: 250_000_000)
                if probe.hasFreshStatus(on: bleManager),
                   bleManager.firmwareMaintenanceActive,
                   bleManager.firmwareMaintenanceCorrelation == expectedCorrelation {
                    status(String(localized: "firmware maintenance ready"))
                    return (expectedCorrelation, currentEpoch)
                }
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw FirmwareUpdateError.maintenanceReconnectFailed
    }

    func exitFirmwareTransfer(bleManager: BLEManager) {
        Task { @MainActor in _ = await cleanupOperation(bleManager: bleManager) }
    }

    func enterDiagnostics(
        bleManager: BLEManager,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession {
        try await beginOperation(mode: .diagnostics, bleManager: bleManager)
        do {
            var session = try await performEnterDiagnostics(bleManager: bleManager, status: status)
            try Task.checkCancellation()
            guard ownsConnection(bleManager) else { throw DeviceOperationCoordinator.Failure.staleOwner }
            session.operationLeaseID = operationLease?.id
            return session
        } catch {
            _ = await cleanupOperation(bleManager: bleManager)
            throw error
        }
    }

    private func performEnterDiagnostics(
        bleManager: BLEManager,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession {
        record(mode: .diagnostics, event: "transfer_requested")
        status(String(localized: "Preparing Bicino for the download…"))
        guard bleManager.isNavigationReady else {
            throw RemoteDeviceDebugError.deviceNotReady
        }
        guard bleManager.supportsRideDiagnostics else {
            throw RemoteDeviceDebugError.unsupportedFirmware
        }
        var enterWasQueued = false
        let lanCredentials = RemoteDebugLANCredentialStore().load()
        do {
            let initialRevision = bleManager.deviceTransferStatusRevision
            let initialErrorSequence = bleManager.deviceTransferLastErrorSequence
            guard bleManager.requestDeviceTransferMode(
                .diagnostics,
                remoteDebugLANCredentials: lanCredentials
            ) else {
                throw RemoteDeviceDebugError.transferCommandNotSent
            }
            enterWasQueued = true
            remoteAcceptancePossible = true
            var session = try await waitForDiagnosticsSession(
                bleManager: bleManager,
                afterRevision: initialRevision,
                afterErrorSequence: initialErrorSequence
            )
            if session.networkTransport == "lan" {
                status(String(localized: "checking local Wi-Fi"))
                let probeResult = try await waitForTransferServer(
                    session: session,
                    statusPath: "device-diagnostics/v1/status",
                    timeout: 4
                )
                if !probeResult.isReady {
                    status(String(localized: "switching to device hotspot"))
                    try await stopDiagnostics(bleManager: bleManager)
                    session = try await enterDiagnosticsHotspotFallback(
                        bleManager: bleManager,
                        status: status
                    )
                }
            }
            session = try await joinDeviceNetworkIfNeeded(
                session: session,
                statusPath: "device-diagnostics/v1/status",
                status: status,
                restartHotspot: { previous in
                    try await self.restartDiagnosticsHotspot(previous, bleManager: bleManager)
                }
            )
            record(
                mode: .diagnostics,
                event: "transfer_ready",
                fields: [
                    "networkTransport": session.networkTransport ?? "unknown",
                    "fallback": String(session.hotspotFallback),
                ]
            )
            return session
        } catch {
            let rejectedBeforeSession = DeviceDiagnosticsRejectionPolicy.rejectedBeforeSession(
                error, currentMode: bleManager.deviceTransferMode
            )
            if enterWasQueued && rejectedBeforeSession {
                remoteAcceptancePossible = false
            }
            if enterWasQueued && !rejectedBeforeSession {
                // An unstructured task does not inherit cancellation from the
                // failed entry attempt. Await its bounded exit handshake so a
                // cancel during status/LAN/hotspot setup cannot strand the
                // device in diagnostics mode or leave the joined AP behind.
                // A fresh firmware rejection while no diagnostics session is
                // active needs no cleanup; returning it immediately preserves
                // the fail-fast contract and its original error code.
                let cleanup = Task { @MainActor [weak self] in
                    guard let self else { return }
                    try? await self.exitDiagnostics(bleManager: bleManager)
                }
                await cleanup.value
            }
            throw error
        }
    }

    /// Replace just the transport, before the first index request. Keep the
    /// operation lease and acquisition journal throughout the BLE handshake.
    private func restartDiagnosticsHotspot(
        _ previous: DeviceTransferSession, bleManager: BLEManager
    ) async throws -> DeviceTransferSession {
        try Task.checkCancellation()
        guard ownsConnection(bleManager), !coordinator.hasPendingApply,
              bleManager.deviceTransferMode == DeviceTransferSession.Mode.diagnostics.rawValue,
              bleManager.deviceTransferGeneration == previous.transferGeneration,
              bleManager.deviceTransferSessionToken == previous.sessionToken else {
            throw DeviceOperationCoordinator.Failure.staleOwner
        }
        try await stopDiagnostics(bleManager: bleManager)
        try Task.checkCancellation()
        guard ownsConnection(bleManager), bleManager.deviceTransferMode.isEmpty,
              bleManager.deviceTransferSessionToken?.isEmpty != false else {
            throw DeviceOperationCoordinator.Failure.staleOwner
        }
        let revision = bleManager.deviceTransferStatusRevision
        let errorSequence = bleManager.deviceTransferLastErrorSequence
        guard bleManager.requestDeviceTransferMode(.diagnostics) else {
            throw RemoteDeviceDebugError.transferCommandNotSent
        }
        remoteAcceptancePossible = true
        let next = try await waitForDiagnosticsSession(
            bleManager: bleManager, afterRevision: revision, afterErrorSequence: errorSequence
        )
        guard DeviceNetworkJoinPolicy.isFreshDiagnosticsHotspot(next, replacing: previous) else {
            throw DeviceOperationCoordinator.Failure.staleOwner
        }
        return next
    }

    private func enterDiagnosticsHotspotFallback(
        bleManager: BLEManager,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession {
        for attempt in 0..<DeviceDiagnosticsHotspotFallbackPolicy
            .maximumAttemptCount {
            try Task.checkCancellation()
            guard ownsConnection(bleManager) else { throw DeviceOperationCoordinator.Failure.staleOwner }
            let fallbackRevision = bleManager.deviceTransferStatusRevision
            let fallbackErrorSequence = bleManager.deviceTransferLastErrorSequence
            guard bleManager.requestDeviceTransferMode(
                .diagnostics,
                remoteDebugHotspotFallbackReason: .endpointUnreachable
            ) else {
                throw RemoteDeviceDebugError.transferCommandNotSent
            }
            remoteAcceptancePossible = true
            do {
                return try await waitForDiagnosticsSession(
                    bleManager: bleManager,
                    afterRevision: fallbackRevision,
                    afterErrorSequence: fallbackErrorSequence
                )
            } catch {
                let hasRetry = attempt + 1 <
                    DeviceDiagnosticsHotspotFallbackPolicy.maximumAttemptCount
                guard hasRetry,
                      DeviceDiagnosticsHotspotFallbackPolicy.shouldRetry(
                        error: error
                      ) else {
                    throw error
                }
                status(String(localized: "retrying device hotspot"))
                record(
                    mode: .diagnostics,
                    event: "hotspot_fallback_retry"
                )
                // Build 98 and earlier can publish the empty exit status
                // before their LAN worker has actually stopped. By the time
                // the first bounded hotspot handshake expires, a compensating
                // exit gives that worker a deterministic cleanup boundary and
                // makes one fresh retry safe.
                try await stopDiagnostics(bleManager: bleManager)
            }
        }
        throw RemoteDeviceDebugError.missingDiagnosticsSession
    }

    private func waitForDiagnosticsSession(
        bleManager: BLEManager,
        afterRevision initialRevision: UInt64,
        afterErrorSequence initialErrorSequence: UInt64?,
        clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) async throws -> DeviceTransferSession {
        // Each link starts without a status, so its first one may carry the
        // device's retained error and must not be read as a fresh rejection.
        let knowsRetainedError = initialRevision != 0
        // Firmware prepares storage and seals the active chunk before it starts
        // LAN association or its hotspot. That takes as long as map entry, so
        // diagnostics shares map startup's absolute readiness window.
        let readySession: DeviceTransferSession? = try await MapTransferStartupPolicy.waitForSession(
            clock: clock,
            sleep: sleep,
            session: {
                if self.operationLease != nil && !self.ownsConnection(bleManager) {
                    throw DeviceOperationCoordinator.Failure.staleOwner
                }
                guard bleManager.deviceTransferStatusRevision != initialRevision else {
                    return nil
                }
                if var session = try self.secureSession(mode: .diagnostics, bleManager: bleManager) {
                    session.diagnosticsStorageBackend = bleManager.deviceStorageBackend
                    return session
                }
                // A fresh entry rejection is authoritative. Do not spend the
                // remainder of the readiness window polling after the device
                // has already classified storage or seal preparation.
                if knowsRetainedError,
                   let failure = DeviceTransferFreshFailurePolicy.failure(
                       after: initialErrorSequence,
                       currentSequence: bleManager.deviceTransferLastErrorSequence,
                       code: bleManager.deviceTransferLastErrorCode,
                       message: bleManager.deviceTransferLastErrorMessage
                   ), DeviceDiagnosticsRejectionPolicy.isSessionEntryFailure(code: failure.code) {
                    throw RemoteDeviceDebugError.rejected(
                        code: failure.code,
                        message: DeviceDiagnosticsRejectionPolicy.message(
                            code: failure.code,
                            fallback: failure.message
                        )
                    )
                }
                return nil
            },
            requestStatus: { _ = bleManager.requestDeviceTransferStatus() }
        )
        if let readySession { return readySession }
        if bleManager.deviceTransferStatusRevision != initialRevision,
           let code = bleManager.deviceTransferLastErrorCode,
           DeviceDiagnosticsRejectionPolicy.isSessionEntryFailure(code: code) {
            let fallback = bleManager.deviceTransferLastErrorMessage
                .flatMap { $0.isEmpty ? nil : $0 }
            throw RemoteDeviceDebugError.rejected(
                code: code,
                message: DeviceDiagnosticsRejectionPolicy.message(
                    code: code,
                    fallback: fallback
                )
            )
        }
        throw RemoteDeviceDebugError.missingDiagnosticsSession
    }

#if HOST_TESTING
    func restartDiagnosticsHotspotForTesting(
        _ previous: DeviceTransferSession, bleManager: BLEManager
    ) async throws -> DeviceTransferSession {
        try await restartDiagnosticsHotspot(previous, bleManager: bleManager)
    }

    func waitForDiagnosticsSessionForTesting(
        bleManager: BLEManager,
        afterRevision initialRevision: UInt64,
        afterErrorSequence initialErrorSequence: UInt64?,
        clock: () -> TimeInterval,
        sleep: (UInt64) async throws -> Void
    ) async throws -> DeviceTransferSession {
        try await waitForDiagnosticsSession(
            bleManager: bleManager,
            afterRevision: initialRevision,
            afterErrorSequence: initialErrorSequence,
            clock: clock,
            sleep: sleep
        )
    }
#endif

    private func stopDiagnostics(bleManager: BLEManager) async throws {
        guard let lease = operationLease, ownsConnection(bleManager),
              lease.mode == DeviceTransferSession.Mode.diagnostics.rawValue,
              bleManager.deviceTransferMode.isEmpty || bleManager.deviceTransferMode == lease.mode,
              authorizationToken == nil || authorizationToken == bleManager.deviceTransferSessionToken,
              authorizationGeneration == nil || authorizationGeneration == bleManager.deviceTransferGeneration else {
            throw DeviceOperationCoordinator.Failure.staleOwner
        }
        let initialRevision = bleManager.deviceTransferStatusRevision
        guard bleManager.requestDeviceTransferExit() else {
            throw RemoteDeviceDebugError.transferCommandNotSent
        }
        _ = await bleManager.waitForNavigationWritesToDrain(timeoutSeconds: 2)
        for attempt in 0..<DeviceTransferHandshakePolicy.remoteDebugExitAttemptCount {
            if operationLease != lease || !ownsConnection(bleManager) {
                throw DeviceOperationCoordinator.Failure.staleOwner
            }
            if bleManager.deviceTransferStatusRevision != initialRevision,
               bleManager.deviceTransferMode.isEmpty,
               bleManager.deviceTransferSessionToken?.isEmpty != false {
                // A cancelled replacement entry needs the same compensating
                // exit as first entry, even before its first status arrives.
                try coordinator.retireAuthorization(lease)
                authorizationToken = nil
                authorizationGeneration = nil
                remoteAcceptancePossible = false
                return
            }
            if DeviceTransferHandshakePolicy.shouldRequestStatus(attempt: attempt) {
                _ = bleManager.requestDeviceTransferStatus()
            }
            try await Task.sleep(
                nanoseconds: DeviceTransferHandshakePolicy.retryIntervalNanoseconds
            )
        }
        // An unanswered exit is never evidence that firmware refused entry.
        throw RemoteDeviceDebugError.diagnosticsExitUnconfirmed
    }

    func exitDiagnostics(bleManager: BLEManager) async throws {
        guard await cleanupOperation(bleManager: bleManager) else {
            throw DeviceOperationCoordinator.Failure.cleanupUnresolved
        }
    }

    func enterRemoteDebug(
        bleManager: BLEManager,
        lanCredentials: RemoteDebugLANCredentials? = nil,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession {
        try await beginOperation(mode: .debug, bleManager: bleManager)
        observeDebugStatus(bleManager: bleManager)
        do {
            var session = try await performEnterRemoteDebug(bleManager: bleManager, lanCredentials: lanCredentials, status: status)
            try Task.checkCancellation()
            guard ownsConnection(bleManager) else { throw DeviceOperationCoordinator.Failure.staleOwner }
            session.operationLeaseID = operationLease?.id
            return session
        } catch {
            _ = await cleanupOperation(bleManager: bleManager)
            throw error
        }
    }

    private func performEnterRemoteDebug(
        bleManager: BLEManager,
        lanCredentials: RemoteDebugLANCredentials? = nil,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession {
        record(mode: .debug, event: "transfer_requested")
        status(lanCredentials == nil
            ? "requesting device hotspot"
            : "trying local Wi-Fi")
        guard bleManager.isNavigationReady else {
            throw RemoteDeviceDebugError.deviceNotReady
        }
        guard bleManager.supportsRemoteDeviceDebug else {
            throw RemoteDeviceDebugError.unsupportedFirmware
        }
        var enterWasQueued = false
        do {
            let initialRevision = bleManager.deviceTransferStatusRevision
            guard bleManager.requestDeviceTransferMode(
                .debug,
                remoteDebugLANCredentials: lanCredentials
            ) else {
                throw RemoteDeviceDebugError.transferCommandNotSent
            }
            enterWasQueued = true
            remoteAcceptancePossible = true

            let session = try await waitForRemoteDebugSession(
                bleManager: bleManager,
                afterRevision: initialRevision
            )
            if session.networkTransport == "lan" {
                // The browser can run on a different computer. The ESP's
                // authenticated BLE status is authoritative that it joined
                // the LAN and published the debug endpoint; the iPhone's own
                // route must not tear down a session another LAN client can
                // already reach.
                status(String(localized: "local Wi-Fi ready"))
                record(
                    mode: .debug,
                    event: "transfer_ready",
                    fields: [
                        "networkTransport": session.networkTransport ?? "unknown",
                        "fallback": String(session.hotspotFallback),
                    ]
                )
                return session
            }
            try await joinDeviceNetworkIfNeeded(
                session: session,
                statusPath: "device-debug/v1/info",
                status: status
            )
            status(session.hotspotFallback
                ? "device hotspot fallback ready"
                : "remote debug session ready")
            record(
                mode: .debug,
                event: "transfer_ready",
                fields: [
                    "networkTransport": session.networkTransport ?? "unknown",
                    "fallback": String(session.hotspotFallback),
                ]
            )
            return session
        } catch {
            // The common cleanup is cancellation-independent and fenced by
            // the exact admitted connection and authorization generation.
            if enterWasQueued {
                try? await exitRemoteDebug(bleManager: bleManager)
            }
            throw error
        }
    }

    private func waitForRemoteDebugSession(
        bleManager: BLEManager,
        afterRevision initialRevision: UInt64
    ) async throws -> DeviceTransferSession {
        for attempt in 0..<DeviceTransferHandshakePolicy.remoteDebugAttemptCount {
            if operationLease != nil && !ownsConnection(bleManager) {
                throw DeviceOperationCoordinator.Failure.staleOwner
            }
            if bleManager.deviceTransferStatusRevision != initialRevision,
               let session = try secureSession(
                mode: .debug,
                bleManager: bleManager
               ) {
                return session
            }
            if DeviceTransferHandshakePolicy.shouldRequestStatus(attempt: attempt) {
                _ = bleManager.requestDeviceTransferStatus()
            }
            try await Task.sleep(
                nanoseconds: DeviceTransferHandshakePolicy.retryIntervalNanoseconds
            )
        }
        if bleManager.deviceTransferStatusRevision != initialRevision,
           let code = bleManager.deviceTransferLastErrorCode,
           !code.isEmpty {
            let message = bleManager.deviceTransferLastErrorMessage
                .flatMap { $0.isEmpty ? nil : $0 } ?? code
            throw RemoteDeviceDebugError.rejected(
                code: code,
                message: message
            )
        }
        throw RemoteDeviceDebugError.missingSession
    }

    func exitRemoteDebug(bleManager: BLEManager) async throws {
        guard operationLease != nil else { throw DeviceOperationCoordinator.Failure.staleOwner }
        guard await cleanupOperation(bleManager: bleManager) else {
            throw DeviceOperationCoordinator.Failure.cleanupUnresolved
        }
    }

    /// The device page can end its own session. Retire our local root only
    /// after another authenticated empty status confirms the same device is
    /// clear; never send a stale exit to a successor operation.
    func reconcileEndedRemoteDebug(bleManager: BLEManager) async {
        guard operationLease?.mode == DeviceTransferSession.Mode.debug.rawValue,
              authorizationToken != nil,
              bleManager.isNavigationReady,
              bleManager.deviceTransferMode.isEmpty,
              bleManager.deviceTransferSessionToken?.isEmpty != false else { return }
        _ = await cleanupOperation(bleManager: bleManager)
    }

    private func observeDebugStatus(bleManager: BLEManager) {
        stopDebugStatusObservation()
        // The manager owns the session even after Settings disappears. Observe
        // readiness too: disconnect clears mode before a reconnect is ready.
        debugStatusObserver = bleManager.$deviceTransferStatusRevision
            .combineLatest(bleManager.$isNavigationReady)
            .sink { [weak self, weak bleManager] _ in
                Task { @MainActor [weak self, weak bleManager] in
                    guard let self, let bleManager else { return }
                    await self.reconcileEndedRemoteDebug(bleManager: bleManager)
                }
            }
        debugStatusPoll = Task { @MainActor [weak self, weak bleManager] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) }
                catch { return }
                guard self?.operationLease?.mode == DeviceTransferSession.Mode.debug.rawValue,
                      let bleManager else { return }
                if bleManager.isNavigationReady {
                    _ = bleManager.requestDeviceTransferStatus()
                }
            }
        }
    }

    private func stopDebugStatusObservation() {
        debugStatusObserver = nil
        debugStatusPoll?.cancel()
        debugStatusPoll = nil
    }

    @discardableResult
    private func joinDeviceNetworkIfNeeded(
        session initialSession: DeviceTransferSession,
        statusPath: String,
        status: @escaping @MainActor (String) -> Void,
        restartHotspot: (@MainActor (DeviceTransferSession) async throws -> DeviceTransferSession)? = nil
    ) async throws -> DeviceTransferSession {
        var session = initialSession
        guard session.baseURL.host == "192.168.4.1",
              let ssid = session.accessPointSSID,
              !ssid.isEmpty else {
            return session
        }

        guard let lease = operationLease else { throw DeviceOperationCoordinator.Failure.staleOwner }
        try coordinator.configure(ssid, for: lease)
#if os(iOS)
        async let savedConfigurations = savedConfigurationSSIDs()
        let initialNetworkObservation = await currentNetworkObservation(
            expectedSSID: ssid
        )
        // A stale association (the phone still reports the accessory SSID
        // after the device restarted its AP) is re-joined once per join: the
        // configuration is removed, then applied once as a join-once network.
        var staleRejoinsUsed = 0
        var rejoinAfterStaleAssociation = false
        if initialNetworkObservation == .target {
            joinedAccessPointSSID = ssid
            status(String(localized: "Verifying the connection to Bicino…"))
            let probe = try await waitForTransferServerOrStaleAssociation(
                session: session,
                statusPath: statusPath,
                networkObservation: initialNetworkObservation,
                attempt: 0,
                rejoinAvailable:
                    DeviceNetworkJoinPolicy.rejoinsAfterStaleAssociation(
                        rejoinsUsed: staleRejoinsUsed
                    )
            )
            if probe.result.isReady {
                return session
            }
            guard probe.staleAssociation else {
                throw OfflineMapPlatformError.transferServerProbeFailed(
                    ssid,
                    probe.result.diagnosticMessage(
                        networkObservation: initialNetworkObservation
                    )
                )
            }
            staleRejoinsUsed += 1
            rejoinAfterStaleAssociation = true
            joinedAccessPointSSID = nil
            status(String(localized: "rejoining device Wi-Fi"))
        } else {
            status(DeviceNetworkJoinPolicy.preparingText)
        }
        var lastApplyError: NSError?
        var lastDiagnostic: String?
        var lastFailureWasServerProbe = false

        // Clear a saved configuration before the first bounded association
        // attempt. An accepted configuration gets a complete association and
        // pinned-probe window before one fresh application is allowed. Never
        // re-prompt after user, policy, or validation denial. After a stale
        // association the removal also drops the phone's old link, so the
        // longer settle applies before the explicit join. With no saved
        // configuration there is nothing to remove or to wait for.
        if DeviceNetworkJoinPolicy.clearsSavedConfiguration(
            ssid: ssid, savedSSIDs: await savedConfigurations,
            afterStaleAssociation: rejoinAfterStaleAssociation
        ) {
            coordinator.removeForRetry(lease)
            try await Task.sleep(
                nanoseconds:
                    DeviceNetworkJoinPolicy.retrySettleDelayNanoseconds(
                        afterAcceptedWithoutAssociation: false,
                        afterStaleAssociation: rejoinAfterStaleAssociation
                    )
            )
        }

        var previousAcceptedWithoutAssociation = false
        for attempt in 0..<DeviceNetworkJoinPolicy.applyAttemptCount {
            lastFailureWasServerProbe = false
            let configuration = DeviceNetworkJoinPolicy.hotspotConfiguration(
                ssid: ssid,
                passphrase: session.accessPointPassphrase
            )
            // A join-once network is disconnected by iOS when the screen sleeps
            // or the app remains backgrounded for 15 seconds. Keep this
            // accessory AP configured for the background URLSession upload and
            // remove it explicitly when transfer mode exits. After iOS accepted
            // that persistent configuration without joining it, the retry
            // joins once explicitly instead.
            let joinOnce = DeviceNetworkJoinPolicy.retryJoinsOnce(
                afterAcceptedWithoutAssociation: previousAcceptedWithoutAssociation,
                afterStaleAssociation: rejoinAfterStaleAssociation
            )
            configuration.joinOnce = joinOnce
            if !joinOnce {
                configuration.lifeTimeInDays = 1
            }

            try Task.checkCancellation()
            status(String(localized: "Waiting for your iPhone’s Join message. Tap Join when it appears."))
            let applyStarted = ProcessInfo.processInfo.systemUptime
            let applyResult = try await apply(
                configuration: configuration,
                ssid: ssid,
                session: session,
                attempt: attempt,
                status: status
            )
            let applyElapsed = ProcessInfo.processInfo.systemUptime - applyStarted
            let applyError = applyResult.error
            var applyFields = [
                "attempt": String(attempt + 1), "phase": "returned",
                "generation": String(session.transferGeneration),
                "durationMs": String(Int(applyElapsed * 1_000)),
                "applyResult": applyResult.resolution == .refused ? "busy" : (applyError == nil ? "accepted" : "error"),
                "result": applyResult.resolution.rawValue,
            ]
            if let applyError {
                applyFields["applyErrorDomain"] = applyError.domain
                applyFields["applyErrorCode"] = String(applyError.code)
            }
            record(mode: session.mode, event: "wifi_apply", fields: applyFields)
            try Task.checkCancellation()
            if applyResult.resolution == .refused ||
                (applyError?.domain == DeviceNetworkJoinPolicy.hotspotErrorDomain &&
                 applyError?.code == NEHotspotConfigurationError.pending.rawValue) {
                throw DeviceOperationCoordinator.Failure.wifiPending
            }
            if let applyError, applyError.domain == DeviceNetworkJoinPolicy.hotspotErrorDomain,
               applyError.code == NEHotspotConfigurationError.userDenied.rawValue {
                throw OfflineMapPlatformError.transferWiFiJoinFailed(ssid, applyError.localizedDescription)
            }
            lastApplyError = applyError
            var associationAccepted = applyError == nil

            if let applyError {
                print(
                    "Device Wi-Fi apply failed: " +
                    DeviceNetworkJoinPolicy.diagnosticMessage(
                        domain: applyError.domain,
                        code: applyError.code,
                        message: applyError.localizedDescription
                    )
                )
                let alreadyAssociated =
                    DeviceNetworkJoinPolicy.isAlreadyAssociated(
                        domain: applyError.domain,
                        code: applyError.code,
                        message: applyError.localizedDescription
                    )
                if alreadyAssociated {
                    associationAccepted = true
                }
            }

            let quickAcceptance = DeviceNetworkJoinPolicy.isQuickAcceptance(
                accepted: associationAccepted, resolution: applyResult.resolution,
                elapsed: applyElapsed, promptShown: applyResult.promptShown
            )
            let observationStarted = ProcessInfo.processInfo.systemUptime
            let networkObservation: DeviceTransferNetworkObservation
            if associationAccepted {
                status(String(localized: "joining device Wi-Fi"))
                networkObservation = try await waitForNetworkObservation(
                    expectedSSID: ssid,
                    timeout:
                        DeviceNetworkJoinPolicy.associationTimeout(
                            quickAcceptance: quickAcceptance
                        )
                )
            } else {
                // A configuration error can race with an already-completed
                // association. Observe the active network once before deciding
                // whether the typed apply error is terminal.
                networkObservation = await currentNetworkObservation(
                    expectedSSID: ssid
                )
            }
            var observationFields = [
                "attempt": String(attempt + 1),
                "result": networkObservation.rawValue,
                "generation": String(session.transferGeneration),
                "durationMs": String(Int((ProcessInfo.processInfo.systemUptime - observationStarted) * 1_000)),
                "applyResult": applyError == nil ? "accepted" : "error",
            ]
            if let applyError {
                observationFields["applyErrorDomain"] = applyError.domain
                observationFields["applyErrorCode"] = String(applyError.code)
            }
            record(
                mode: session.mode,
                event: "wifi_observation",
                fields: observationFields
            )

            previousAcceptedWithoutAssociation =
                DeviceNetworkJoinPolicy.acceptedWithoutAssociation(
                    applyAccepted: applyError == nil,
                    observation: networkObservation
                )
            if networkObservation == .other {
                if let applyError,
                   !DeviceNetworkJoinPolicy.shouldRetry(
                    domain: applyError.domain,
                    code: applyError.code
                   ) {
                    // A timed-out apply can still be showing its system
                    // prompt. Keep the typed failure and never overlap it
                    // with another configuration request.
                    break
                }
                lastDiagnostic = "the iPhone stayed on another Wi-Fi network"
                lastApplyError = nil
            } else if associationAccepted || networkObservation == .target {
                joinedAccessPointSSID = ssid
                status(String(localized: "Verifying the connection to Bicino…"))
                let probe = try await waitForTransferServerOrStaleAssociation(
                    session: session,
                    statusPath: statusPath,
                    networkObservation: networkObservation,
                    attempt: attempt,
                    quickAcceptance: quickAcceptance,
                    rejoinAvailable:
                        DeviceNetworkJoinPolicy.rejoinsAfterStaleAssociation(
                            rejoinsUsed: staleRejoinsUsed
                        ) &&
                        DeviceNetworkJoinPolicy.hasAnotherAssociationAttempt(
                            after: attempt
                        )
                )
                let result = probe.result
                if result.isReady {
                    print("Device Wi-Fi ready: pinned endpoint verified")
                    return session
                }
                lastApplyError = nil
                lastDiagnostic = result.diagnosticMessage(
                    networkObservation: networkObservation
                )
                lastFailureWasServerProbe = !DeviceNetworkJoinPolicy.neverJoined(
                    observation: networkObservation, probe: result
                )
                if probe.staleAssociation {
                    staleRejoinsUsed += 1
                    rejoinAfterStaleAssociation = true
                } else if !result.shouldRetry || networkObservation == .target {
                    break
                }
            } else if let applyError,
                      !DeviceNetworkJoinPolicy.shouldRetry(
                        domain: applyError.domain,
                        code: applyError.code
                      ) {
                break
            }

            if DeviceNetworkJoinPolicy.hasAnotherAssociationAttempt(
                after: attempt
            ) {
                try Task.checkCancellation()
                coordinator.removeForRetry(lease)
                joinedAccessPointSSID = nil
                if let restartHotspot, DeviceNetworkJoinPolicy.shouldRestartHotspot(
                    mode: session.mode, attempt: attempt, resolution: applyResult.resolution,
                    accepted: applyError == nil, observation: networkObservation
                ) {
                    status(String(localized: "Restarting Bicino’s Wi-Fi. Tap Join again when asked."))
                    record(mode: session.mode, event: "wifi_apply", fields: [
                        "phase": "hotspot_restart", "generation": String(session.transferGeneration)
                    ])
                    session = try await restartHotspot(session)
                } else {
                    status(String(localized: "rejoining device Wi-Fi"))
                }
                try await Task.sleep(
                    nanoseconds:
                        DeviceNetworkJoinPolicy.retrySettleDelayNanoseconds(
                            afterAcceptedWithoutAssociation:
                                previousAcceptedWithoutAssociation,
                            afterStaleAssociation: rejoinAfterStaleAssociation
                        )
                )
            }
        }

        coordinator.removeForRetry(lease)
        joinedAccessPointSSID = nil
        let diagnostic = lastApplyError.map {
            DeviceNetworkJoinPolicy.diagnosticMessage(
                domain: $0.domain,
                code: $0.code,
                message: $0.localizedDescription
            )
        } ?? lastDiagnostic ??
            "no authenticated pinned HTTP 200 before the deadline"
        // The log keeps the error's domain and code; the rider reads the text.
        print("Device Wi-Fi unavailable: \(diagnostic)")
        if lastFailureWasServerProbe {
            throw OfflineMapPlatformError.transferServerProbeFailed(
                ssid,
                diagnostic
            )
        }
        throw OfflineMapPlatformError.transferWiFiJoinFailed(
            ssid, lastApplyError?.localizedDescription ?? diagnostic)
#else
        return session
#endif
    }

    // The per-download manager may be gone by the time iOS answers.
    // Bind evidence to the original operation without retaining the manager.
    func makeLateApplyRecorder(
        lease: DeviceOperationCoordinator.Lease, attempt: Int, generation: UInt32, started: TimeInterval
    ) -> @MainActor @Sendable (NSError?) -> Void {
        { [weak recorder = diagnosticsRecorder] error in
            var fields = DeviceNetworkJoinPolicy.lateCallbackFields(
                error: error, elapsed: ProcessInfo.processInfo.systemUptime - started
            )
            fields["attempt"] = String(attempt + 1)
            fields["generation"] = String(generation)
            fields["operationId"] = lease.id.uuidString.lowercased()
            fields["mode"] = lease.mode
            recorder?.record(category: .transfer, event: "wifi_apply", fields: fields)
        }
    }

#if os(iOS)
    private func apply(
        configuration: NEHotspotConfiguration,
        ssid: String,
        session: DeviceTransferSession,
        attempt: Int,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> (
        error: NSError?, resolution: DeviceNetworkJoinPolicy.ApplyResolution, promptShown: Bool
    ) {
        guard let lease = operationLease else { throw DeviceOperationCoordinator.Failure.staleOwner }
        let coordinator = self.coordinator
        let applyStarted = ProcessInfo.processInfo.systemUptime
        let mode = session.mode
        let generation = session.transferGeneration
        let timeout = DeviceNetworkJoinPolicy.configurationApplyTimeout(for: mode)
        let gate = DeviceNetworkApplyGate()
        var observer: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var prompt = DeviceNetworkPromptTimeline()
        let recordPrompt: (DeviceNetworkPromptTimeline.Phase?) -> Void = { [weak self] phase in
            guard let self, let phase, gate.isPending else { return }
            self.record(mode: mode, event: "wifi_apply", fields: [
                "attempt": String(attempt + 1), "phase": phase.rawValue,
                "generation": String(generation),
                "durationMs": String(Int((ProcessInfo.processInfo.systemUptime - applyStarted) * 1_000)),
            ])
            if phase == .closed { status(String(localized: "joining device Wi-Fi")) }
        }
        let promptObservers = [
            NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
                .sink { _ in recordPrompt(prompt.appBecameInactive()) },
            NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
                .sink { _ in recordPrompt(prompt.appBecameActive()) },
        ]
        defer {
            promptObservers.forEach { $0.cancel() }
            observer?.cancel()
            deadline?.cancel()
        }
        let (error, resolution) = try await gate.wait {
            let applyID: UUID
            do {
                applyID = try coordinator.beginApply(lease)
            } catch DeviceOperationCoordinator.Failure.wifiPending {
                gate.resolve(.refused)
                return
            }
            var requestedFields = [
                "attempt": String(attempt + 1), "phase": "requested",
                "generation": String(generation),
                "kind": configuration.joinOnce ? "join_once" : "persistent",
            ]
            requestedFields["durationMs"] = millisecondsSinceTransferRequest
            record(mode: mode, event: "wifi_apply", fields: requestedFields)
            let lateCallback = makeLateApplyRecorder(lease: lease, attempt: attempt,
                                                     generation: generation, started: applyStarted)
            NEHotspotConfigurationManager.shared.apply(configuration) { error in
                Task { @MainActor in
                    coordinator.finishApply(applyID, for: lease)
                    if !gate.resolve(.callback, error: error as NSError?) {
                        lateCallback(error as NSError?)
                    }
                }
            }
            deadline = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                gate.resolve(.timeout, error: DeviceNetworkJoinPolicy.configurationApplyTimeoutError(after: timeout))
            }
            // The phone may associate before iOS calls back. The pinned probe
            // still has to succeed before we can use the connection.
            observer = Task { @MainActor [weak self] in
                while gate.isPending {
                    do {
                        try await Task.sleep(nanoseconds: DeviceNetworkJoinPolicy.applyObservationIntervalNanoseconds)
                    } catch { return }
                    guard let self, gate.isPending else { return }
                    let observation = await self.currentNetworkObservation(expectedSSID: ssid)
                    if DeviceNetworkJoinPolicy.applyWaitDecision(
                        elapsed: ProcessInfo.processInfo.systemUptime - applyStarted,
                        observation: observation, timeout: timeout
                    ) == .associated {
                        gate.resolve(.associated)
                    }
                }
            }
        }
        return (error, resolution, prompt.wasShown)
    }

    /// The networks this app has configured, or nil when iOS does not answer.
    private func savedConfigurationSSIDs() async -> [String]? {
        let gate = DeviceNetworkQueryGate<[String]?>()
        return await withCheckedContinuation { continuation in
            gate.install(continuation)
            NEHotspotConfigurationManager.shared.getConfiguredSSIDs { @Sendable ssids in
                gate.resolve(ssids)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + DeviceNetworkJoinPolicy.savedConfigurationsFetchTimeout
            ) { @Sendable in
                gate.resolve(nil)
            }
        }
    }

    private func currentNetworkObservation(
        expectedSSID: String
    ) async -> DeviceTransferNetworkObservation {
        let gate = DeviceNetworkQueryGate<DeviceTransferNetworkObservation>()
        return await withCheckedContinuation { continuation in
            gate.install(continuation)
            NEHotspotNetwork.fetchCurrent { network in
                gate.resolve(
                    DeviceTransferNetworkObservation.classify(
                        currentSSID: network?.ssid,
                        expectedSSID: expectedSSID
                    )
                )
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() +
                    DeviceNetworkJoinPolicy.currentNetworkFetchTimeout
            ) {
                gate.resolve(.unavailable)
            }
        }
    }

    private func waitForNetworkObservation(
        expectedSSID: String,
        timeout: TimeInterval
    ) async throws -> DeviceTransferNetworkObservation {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var latest = DeviceTransferNetworkObservation.unavailable
        while true {
            latest = await currentNetworkObservation(expectedSSID: expectedSSID)
            if latest == .target ||
                ProcessInfo.processInfo.systemUptime >= deadline {
                return latest
            }
            try await Task.sleep(
                nanoseconds:
                    DeviceNetworkJoinPolicy
                        .associationObservationRetryNanoseconds
            )
        }
    }
#endif

    /// Probes the pinned endpoint on a confirmed association and ends the
    /// window early when that association proves stale (every probe fails
    /// before a connection starts), so the caller can re-join once.
    private func waitForTransferServerOrStaleAssociation(
        session: DeviceTransferSession,
        statusPath: String,
        networkObservation: DeviceTransferNetworkObservation,
        attempt: Int,
        quickAcceptance: Bool = false,
        rejoinAvailable: Bool
    ) async throws -> (
        result: DeviceTransferServerProbeResult,
        staleAssociation: Bool
    ) {
        var consecutiveNoRouteProbes = 0
        var staleAssociation = false
        var staleElapsed: TimeInterval = 0
        let result = try await waitForTransferServer(
            session: session,
            statusPath: statusPath,
            networkObservation: networkObservation,
            abandon: { _, elapsed, probe in
                consecutiveNoRouteProbes =
                    DeviceNetworkJoinPolicy.consecutiveNoRouteProbes(
                        after: consecutiveNoRouteProbes,
                        probe: probe
                    )
                if DeviceNetworkJoinPolicy.quickAcceptanceFailed(
                    quickAcceptance: quickAcceptance,
                    observation: networkObservation,
                    consecutiveNoRouteProbes: consecutiveNoRouteProbes
                ) { return true }
                guard rejoinAvailable,
                      DeviceNetworkJoinPolicy.staleAssociationSuspected(
                        observation: networkObservation,
                        consecutiveNoRouteProbes: consecutiveNoRouteProbes,
                        elapsed: elapsed
                      ) else { return false }
                staleAssociation = true
                staleElapsed = elapsed
                return true
            }
        )
        if staleAssociation {
            var fields = DeviceNetworkJoinPolicy.staleRejoinFields(
                consecutiveNoRouteProbes: consecutiveNoRouteProbes,
                elapsed: staleElapsed
            )
            fields["attempt"] = String(attempt + 1)
            fields["generation"] = String(session.transferGeneration)
            record(mode: session.mode, event: "wifi_apply", fields: fields)
            print(
                "Device Wi-Fi association stale after " +
                "\(consecutiveNoRouteProbes) no-route probes; rejoining once"
            )
        }
        return (result, staleAssociation)
    }

    private func waitForTransferServer(
        session: DeviceTransferSession,
        statusPath: String,
        timeout: TimeInterval? = nil,
        networkObservation: DeviceTransferNetworkObservation = .unavailable,
        abandon: (Int, TimeInterval, DeviceTransferServerProbeResult) -> Bool = { _, _, _ in false }
    ) async throws -> DeviceTransferServerProbeResult {
        let absoluteTimeout = max(
            1,
            timeout ?? DeviceTransferServerProbePolicy.absoluteTimeout
        )
        let diagnostics = DeviceTransferPinnedSessionDiagnostics()
        guard let urlSession = DeviceTransferPinnedSessionFactory.make(
            configuration: DeviceTransferServerProbePolicy
                .makeSessionConfiguration(
                    resourceTimeout: min(
                        DeviceTransferServerProbePolicy.resourceTimeout,
                        absoluteTimeout
                    )
                ),
            baseURL: session.baseURL,
            certificateSHA256: session.tlsCertificateSHA256,
            diagnostics: diagnostics
        ) else {
            let result = DeviceTransferServerProbeResult(
                outcome: .invalidPinnedSession,
                diagnostics: diagnostics.snapshot()
            )
            recordProbe(
                session: session,
                attempt: 1,
                networkObservation: networkObservation,
                result: result
            )
            return result
        }
        defer { urlSession.invalidateAndCancel() }

        return try await DeviceTransferServerProbePolicy.waitForReadiness(
            timeout: absoluteTimeout,
            clock: { ProcessInfo.processInfo.systemUptime },
            sleep: { try await Task.sleep(nanoseconds: $0) },
            probe: { remaining in
                diagnostics.reset()
                return try await self.probeTransferServer(
                    transferSession: session,
                    statusPath: statusPath,
                    urlSession: urlSession,
                    diagnostics: diagnostics,
                    requestTimeout: remaining
                )
            },
            observe: { attempt, elapsed, remaining, result in
                self.recordProbe(
                    session: session, attempt: attempt,
                    networkObservation: networkObservation, result: result,
                    elapsed: elapsed, remaining: remaining
                )
            },
            abandon: abandon
        )
    }

    nonisolated static func removeAccessoryNetworkConfiguration(ssid: String) {
#if os(iOS)
        guard !ssid.isEmpty else { return }
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
#endif
    }

    private func probeTransferServer(
        transferSession: DeviceTransferSession,
        statusPath: String,
        urlSession: URLSession,
        diagnostics: DeviceTransferPinnedSessionDiagnostics,
        requestTimeout: TimeInterval
    ) async throws -> DeviceTransferServerProbeResult {
        let url = transferSession.baseURL.appendingPathComponent(statusPath)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = requestTimeout
        if let sessionToken = transferSession.sessionToken,
           !sessionToken.isEmpty {
            request.setValue(
                sessionToken,
                forHTTPHeaderField: "X-BikeComputer-Transfer-Token"
            )
        }

        do {
            let (_, response) = try await urlSession.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                return DeviceTransferServerProbeResult(
                    outcome: .invalidResponse,
                    diagnostics: diagnostics.snapshot()
                )
            }
            return DeviceTransferServerProbeResult(
                outcome: response.statusCode == 200
                    ? .ready
                    : .httpStatus(response.statusCode),
                diagnostics: diagnostics.snapshot()
            )
        } catch {
            try Task.checkCancellation()
            let error = error as NSError
            diagnostics.record(error: error)
            return DeviceTransferServerProbeResult(
                outcome: .transportError(
                    domain: error.domain,
                    code: error.code
                ),
                diagnostics: diagnostics.snapshot()
            )
        }
    }

    private func recordProbe(
        session: DeviceTransferSession,
        attempt: Int,
        networkObservation: DeviceTransferNetworkObservation,
        result: DeviceTransferServerProbeResult,
        elapsed: TimeInterval = 0,
        remaining: TimeInterval = 0
    ) {
        var fields = result.diagnostics.diagnosticFields
        fields["attempt"] = String(attempt)
        fields["generation"] = String(session.transferGeneration)
        fields["readinessElapsedMs"] = String(Int(elapsed * 1_000))
        fields["readinessRemainingMs"] = String(Int(remaining * 1_000))
        fields["networkObservation"] = networkObservation.rawValue
        fields["outcome"] = result.diagnosticCode
        switch result.outcome {
        case .httpStatus(let status):
            fields["httpStatus"] = String(status)
        case .transportError(let domain, let code):
            fields["errorDomain"] = domain
            fields["errorCode"] = String(code)
        case .ready, .invalidPinnedSession, .invalidResponse:
            break
        }
        record(mode: session.mode, event: "server_probe", fields: fields)
        print(
            "Device transfer probe attempt=\(attempt) " +
            "network=\(networkObservation.rawValue) " +
            "outcome=\(result.diagnosticCode)"
        )
    }
}
