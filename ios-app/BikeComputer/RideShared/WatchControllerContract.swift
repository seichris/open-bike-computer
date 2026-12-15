import CryptoKit
import Foundation

enum WatchControllerContractError: Error, Equatable {
    case invalidDeviceID
    case invalidControllerID
    case invalidCredentialKey
    case invalidChallenge
    case invalidProof
    case invalidEnvelope
}

enum PhoneWatchControllerTransportError: Error, Sendable {
    case watchUnavailable
    case invalidRequest
    case invalidResponse
    case rejected(String)
    case transport(String)
}

protocol PhoneWatchControllerTransporting: AnyObject {
    func sendWatchControllerRequest(
        _ request: WatchControllerRequestV1,
        completion: @escaping @Sendable (
            Result<WatchControllerResponseV1,
                   PhoneWatchControllerTransportError>
        ) -> Void
    )

    func queueWatchControllerRevocation(
        _ request: WatchControllerRequestV1
    )

    /// Durably asks the Watch to reconcile an exact phone handoff before an
    /// explicit iPhone discovery attempt. The Watch releases only after its
    /// navigation and workout restoration proves there is no active demand.
    func queueWatchDirectRideReconciliation(
        _ request: WatchDirectRideReconciliationRequestV1
    )
}

struct WatchControllerCredentialV1: Codable, Equatable, Sendable {
    static let schemaVersion = 1

    let schema: Int
    let deviceID: String
    let controllerID: Data
    let key: Data
    let createdAt: Date

    init(
        deviceID: String,
        controllerID: Data,
        key: Data,
        createdAt: Date = Date()
    ) throws {
        let normalizedDeviceID = deviceID.lowercased()
        guard Self.isHex(normalizedDeviceID, byteCount: 16) else {
            throw WatchControllerContractError.invalidDeviceID
        }
        guard controllerID.count == 16,
              controllerID.contains(where: { $0 != 0 }) else {
            throw WatchControllerContractError.invalidControllerID
        }
        guard key.count == 32, key.contains(where: { $0 != 0 }) else {
            throw WatchControllerContractError.invalidCredentialKey
        }
        schema = Self.schemaVersion
        self.deviceID = normalizedDeviceID
        self.controllerID = controllerID
        self.key = key
        self.createdAt = createdAt
    }

    var controllerIDHex: String { controllerID.watchControllerHex }

    func validated() throws -> Self {
        guard schema == Self.schemaVersion else {
            throw WatchControllerContractError.invalidEnvelope
        }
        return try Self(
            deviceID: deviceID,
            controllerID: controllerID,
            key: key,
            createdAt: createdAt
        )
    }

    private static func isHex(_ value: String, byteCount: Int) -> Bool {
        value.count == byteCount * 2 &&
            value.utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57) ||
                    ($0 >= 97 && $0 <= 102)
            }
    }
}

enum WatchControllerMessageOperationV1: String, Codable, Sendable {
    case proveEnrollment
    case promote
    case revoke
}

struct WatchControllerRequestV1: Codable, Equatable, Sendable {
    static let schemaVersion = 1

    let schema: Int
    let requestID: UUID
    let operation: WatchControllerMessageOperationV1
    let deviceID: String
    let controllerID: Data
    let credential: WatchControllerCredentialV1?
    let challenge: Data?

    init(
        requestID: UUID = UUID(),
        operation: WatchControllerMessageOperationV1,
        deviceID: String,
        controllerID: Data,
        credential: WatchControllerCredentialV1? = nil,
        challenge: Data? = nil
    ) {
        schema = Self.schemaVersion
        self.requestID = requestID
        self.operation = operation
        self.deviceID = deviceID.lowercased()
        self.controllerID = controllerID
        self.credential = credential
        self.challenge = challenge
    }

    func validated() throws -> Self {
        guard schema == Self.schemaVersion,
              deviceID.count == 32,
              deviceID.utf8.allSatisfy({
                  ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
              }),
              controllerID.count == 16,
              controllerID.contains(where: { $0 != 0 }) else {
            throw WatchControllerContractError.invalidEnvelope
        }
        switch operation {
        case .proveEnrollment:
            guard let credential = try credential?.validated(),
                  credential.deviceID == deviceID,
                  credential.controllerID == controllerID,
                  let challenge,
                  challenge.count == 16 else {
                throw WatchControllerContractError.invalidEnvelope
            }
        case .promote, .revoke:
            guard credential == nil, challenge == nil else {
                throw WatchControllerContractError.invalidEnvelope
            }
        }
        return self
    }

    func encoded() throws -> Data {
        try PropertyListEncoder().encode(validated())
    }

    static func decode(_ data: Data) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: data).validated()
    }
}

struct WatchControllerResponseV1: Codable, Equatable, Sendable {
    static let schemaVersion = 1

    let schema: Int
    let requestID: UUID
    let accepted: Bool
    let proof: Data?
    let errorCode: String?

    init(
        requestID: UUID,
        accepted: Bool,
        proof: Data? = nil,
        errorCode: String? = nil
    ) {
        schema = Self.schemaVersion
        self.requestID = requestID
        self.accepted = accepted
        self.proof = proof
        self.errorCode = errorCode
    }

    func validated() throws -> Self {
        guard schema == Self.schemaVersion,
              accepted ? errorCode == nil : proof == nil,
              proof == nil || proof?.count == 32 else {
            throw WatchControllerContractError.invalidEnvelope
        }
        return self
    }

    func encoded() throws -> Data {
        try PropertyListEncoder().encode(validated())
    }

    static func decode(_ data: Data) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: data).validated()
    }
}

/// Receipt for keychain application, distinct from WatchConnectivity delivery.
/// The echoed revoke request carries identifiers only; validation forbids keys.
struct WatchControllerRevocationReceiptV1: Codable, Equatable, Sendable {
    static let userInfoPayloadKey = "watchControllerRevocationReceiptV1"
    /// Application-context flag from Watch builds that send applied receipts.
    static let supportedContextKey = "bicino.controller.revocationReceipt"
    let request: WatchControllerRequestV1
    let response: WatchControllerResponseV1

    func validated() throws -> Self {
        _ = try request.validated()
        _ = try response.validated()
        guard request.operation == .revoke, request.requestID == response.requestID,
              response.proof == nil else { throw WatchControllerContractError.invalidEnvelope }
        return self
    }
    func encoded() throws -> Data { try PropertyListEncoder().encode(validated()) }
    static func decode(_ data: Data) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: data).validated()
    }
}

/// Persist `requests` before transport submission. Transport admission/completion
/// never changes this state; only the exact applied receipt can settle an intent.
struct WatchControllerRevocationOutboxV1 {
    private(set) var requests: [WatchControllerRequestV1]

    init(requests: [WatchControllerRequestV1] = []) {
        self.requests = requests.filter { $0.operation == .revoke && (try? $0.validated()) != nil }
    }

    @discardableResult
    mutating func enqueue(_ request: WatchControllerRequestV1) -> Bool {
        guard request.operation == .revoke, (try? request.validated()) != nil,
              !requests.contains(where: { $0.deviceID == request.deviceID &&
                  $0.controllerID == request.controllerID }) else { return false }
        requests.append(request)
        return true
    }

    /// Settles a request on WatchConnectivity delivery. Only for Watch builds
    /// that do not advertise applied receipts.
    @discardableResult
    mutating func settleDelivered(_ request: WatchControllerRequestV1) -> Bool {
        guard requests.contains(request) else { return false }
        requests.removeAll { $0 == request }
        return true
    }

    @discardableResult
    mutating func apply(_ receipt: WatchControllerRevocationReceiptV1) -> Bool {
        guard (try? receipt.validated()) != nil, receipt.response.accepted,
              requests.contains(receipt.request) else { return false }
        requests.removeAll { $0 == receipt.request }
        return true
    }
}

enum WatchControllerCryptographyV1 {
    static func enrollmentProof(
        credential: WatchControllerCredentialV1,
        challenge: Data
    ) throws -> Data {
        let credential = try credential.validated()
        guard challenge.count == 16 else {
            throw WatchControllerContractError.invalidChallenge
        }
        let message = Data(
            "watch-enroll1|\(credential.deviceID)|\(credential.controllerIDHex)|\(challenge.watchControllerHex)".utf8
        )
        let authenticationCode = HMAC<SHA256>.authenticationCode(
            for: message,
            using: SymmetricKey(data: credential.key)
        )
        return Data(authenticationCode)
    }
}

enum WatchControllerTransportV1 {
    static let userInfoPayloadKey = "watchControllerRequestV1"
}

enum WatchDirectRidePreparationOperationV1: String, Codable, Equatable,
    Sendable {
    case prepare
    case release
}

/// Synchronous admission result for a Watch-to-iPhone preparation message.
/// A caller must not treat invoking a callback as delivery: only `submitted`
/// means WatchConnectivity accepted the message or a durable local release.
enum WatchDirectRidePreparationSubmissionDispositionV1: Equatable, Sendable {
    case submitted
    case transportUnavailable
    case activationPending
    case counterpartUnreachable
    case encodingFailed
}

/// The logical handoff identity survives retries and Watch relaunches. Each
/// transport attempt gets a fresh request ID, while `preparationID` remains
/// stable so both peers can make prepare/release idempotent.
struct WatchDirectRidePreparationIntentV1: Codable, Equatable, Sendable {
    static let schemaVersion = 1

    let schema: Int
    let preparationID: UUID
    let operation: WatchDirectRidePreparationOperationV1
    let deviceID: String

    init(
        preparationID: UUID,
        operation: WatchDirectRidePreparationOperationV1,
        deviceID: String
    ) throws {
        let request = try WatchDirectRidePreparationRequestV1(
            preparationID: preparationID,
            operation: operation,
            deviceID: deviceID
        )
        schema = Self.schemaVersion
        self.preparationID = request.preparationID
        self.operation = request.operation
        self.deviceID = request.deviceID
    }

    func validated() throws -> Self {
        guard schema == Self.schemaVersion else {
            throw WatchControllerContractError.invalidEnvelope
        }
        return try Self(
            preparationID: preparationID,
            operation: operation,
            deviceID: deviceID
        )
    }

    func request(requestID: UUID = UUID()) throws
        -> WatchDirectRidePreparationRequestV1 {
        let validated = try validated()
        return try WatchDirectRidePreparationRequestV1(
            requestID: requestID,
            preparationID: validated.preparationID,
            operation: validated.operation,
            deviceID: validated.deviceID
        )
    }

    func encoded() throws -> Data {
        try PropertyListEncoder().encode(validated())
    }

    static func decode(_ data: Data) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: data).validated()
    }
}

enum WatchDirectRidePreparationRetryPolicyV1 {
    static let responseTimeoutSeconds: Double = 5

    static func delaySeconds(afterAttempt attempt: Int) -> Double {
        let normalizedAttempt = max(1, min(attempt, 6))
        return min(pow(2, Double(normalizedAttempt - 1)), 30)
    }
}

struct WatchDirectRidePreparationRequestV1: Codable, Equatable, Sendable {
    static let schemaVersion = 1
    static let userInfoPayloadKey = "watchDirectRidePreparationRequestV1"

    let schema: Int
    let requestID: UUID
    let preparationID: UUID
    let operation: WatchDirectRidePreparationOperationV1
    let deviceID: String
    let supportsConnectedYield: Bool?

    init(
        requestID: UUID = UUID(),
        preparationID: UUID,
        operation: WatchDirectRidePreparationOperationV1,
        deviceID: String,
        supportsConnectedYield: Bool? = true
    ) throws {
        let deviceID = deviceID.lowercased()
        guard deviceID.count == 32,
              deviceID.utf8.allSatisfy({
                  ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
              }) else {
            throw WatchControllerContractError.invalidDeviceID
        }
        schema = Self.schemaVersion
        self.requestID = requestID
        self.preparationID = preparationID
        self.operation = operation
        self.deviceID = deviceID
        self.supportsConnectedYield = supportsConnectedYield
    }

    func validated() throws -> Self {
        guard schema == Self.schemaVersion else {
            throw WatchControllerContractError.invalidEnvelope
        }
        return try Self(
            requestID: requestID,
            preparationID: preparationID,
            operation: operation,
            deviceID: deviceID,
            supportsConnectedYield: supportsConnectedYield
        )
    }

    func encoded() throws -> Data {
        try PropertyListEncoder().encode(validated())
    }

    static func decode(_ data: Data) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: data).validated()
    }
}

/// What the phone needs from a reconciled direct-ride handoff.
enum WatchDirectRideReconciliationPurposeV1: String, Codable, Equatable,
    Sendable {
    /// Release the exact handoff once the Watch has no ride demand left.
    case releaseWhenIdle
    /// iPhone navigation needs the single Bicino link. The Watch hands it back
    /// even during an active ride and keeps its demand until the phone accepts
    /// a later preparation.
    case phoneNavigation
}

/// An idempotent phone-to-Watch request to reconcile a persisted direct-ride
/// handoff. It is keyed to the same exact preparation identity as release, so
/// delayed requests cannot affect a successor ride.
struct WatchDirectRideReconciliationRequestV1:
    Codable, Equatable, Sendable {
    static let schemaVersion = 1
    static let userInfoPayloadKey =
        "watchDirectRideReconciliationRequestV1"

    let schema: Int
    let requestID: UUID
    let preparationID: UUID
    let deviceID: String
    let purpose: WatchDirectRideReconciliationPurposeV1

    private enum CodingKeys: String, CodingKey {
        case schema, requestID, preparationID, deviceID, purpose
    }

    init(
        requestID: UUID = UUID(),
        preparationID: UUID,
        deviceID: String,
        purpose: WatchDirectRideReconciliationPurposeV1 = .releaseWhenIdle
    ) throws {
        let validatedIdentity = try WatchDirectRidePreparationRequestV1(
            requestID: requestID,
            preparationID: preparationID,
            operation: .release,
            deviceID: deviceID
        )
        schema = Self.schemaVersion
        self.requestID = validatedIdentity.requestID
        self.preparationID = validatedIdentity.preparationID
        self.deviceID = validatedIdentity.deviceID
        self.purpose = purpose
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema = try values.decode(Int.self, forKey: .schema)
        requestID = try values.decode(UUID.self, forKey: .requestID)
        preparationID = try values.decode(UUID.self, forKey: .preparationID)
        deviceID = try values.decode(String.self, forKey: .deviceID)
        // Earlier iPhone builds sent only idle-release requests. Earlier Watch
        // builds ignore this key and keep treating every request that way.
        purpose = try values.decodeIfPresent(
            WatchDirectRideReconciliationPurposeV1.self,
            forKey: .purpose
        ) ?? .releaseWhenIdle
    }

    func validated() throws -> Self {
        guard schema == Self.schemaVersion else {
            throw WatchControllerContractError.invalidEnvelope
        }
        return try Self(
            requestID: requestID,
            preparationID: preparationID,
            deviceID: deviceID,
            purpose: purpose
        )
    }

    func encoded() throws -> Data {
        try PropertyListEncoder().encode(validated())
    }

    static func decode(_ data: Data) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: data).validated()
    }
}

enum WatchDirectRideReconciliationPolicyV1 {
    /// Keeps the exact discovery request alive for a late durable release, but
    /// replaces the progress claim with actionable guidance after this delay.
    static let phoneWaitTimeoutSeconds: Double = 8

    /// Returns the phone's queue after an in-flight request was abandoned. A
    /// request queued for the same handoff since then is newer and carries the
    /// phone's current purpose, so the abandoned one must not replace it.
    static func requeueing(
        _ abandoned: WatchDirectRideReconciliationRequestV1,
        into pending: [WatchDirectRideReconciliationRequestV1]
    ) -> [WatchDirectRideReconciliationRequestV1] {
        guard !pending.contains(where: {
            $0.deviceID == abandoned.deviceID &&
                $0.preparationID == abandoned.preparationID
        }) else { return pending }
        return pending + [abandoned]
    }

    /// Removes a finished transfer from the phone's in-flight record. A failed
    /// transfer is resent only while that record still owns it: a flush may
    /// already have requeued it as abandoned and sent a newer request since.
    static func finishing(
        _ payload: Data,
        failed: Bool,
        inFlight: [Data]
    ) -> (inFlight: [Data], resend: Bool) {
        guard let index = inFlight.firstIndex(of: payload) else {
            return (inFlight, false)
        }
        var remaining = inFlight
        remaining.remove(at: index)
        return (remaining, failed)
    }
}

/// What keeps the Bicino on iPhone when it rejects a preparation with
/// `phone_navigation_active`. The code stays the same for every Watch build;
/// the activity rides beside it so a current Watch can say which one it is.
enum WatchDirectRidePhoneActivityV1: String, Codable, Equatable, Sendable {
    /// iPhone navigation needs the link while it runs.
    case navigation
    /// iPhone records its own ride, or has not finished recovering one.
    case recording
}

struct WatchDirectRidePreparationResponseV1: Codable, Equatable, Sendable {
    static let schemaVersion = 1
    static let phoneBusyCode = "phone_navigation_active"

    let schema: Int
    let requestID: UUID
    let accepted: Bool
    let errorCode: String?
    /// Absent from earlier iPhone builds and ignored by earlier Watch builds.
    let phoneActivity: WatchDirectRidePhoneActivityV1?
    let connectedYield: Bool?

    private enum CodingKeys: String, CodingKey {
        case schema, requestID, accepted, errorCode, phoneActivity, connectedYield
    }

    init(
        requestID: UUID,
        accepted: Bool,
        errorCode: String? = nil,
        phoneActivity: WatchDirectRidePhoneActivityV1? = nil,
        connectedYield: Bool? = nil
    ) {
        schema = Self.schemaVersion
        self.requestID = requestID
        self.accepted = accepted
        self.errorCode = errorCode.map { String($0.prefix(64)) }
        self.phoneActivity = phoneActivity
        self.connectedYield = connectedYield
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema = try values.decode(Int.self, forKey: .schema)
        requestID = try values.decode(UUID.self, forKey: .requestID)
        accepted = try values.decode(Bool.self, forKey: .accepted)
        connectedYield = try values.decodeIfPresent(Bool.self, forKey: .connectedYield)
        errorCode = try values.decodeIfPresent(String.self, forKey: .errorCode)
        // A later iPhone may name an activity this build does not know. The
        // rejection still applies, so the activity reads as unspecified.
        let activity = try? values.decodeIfPresent(
            String.self,
            forKey: .phoneActivity
        )
        phoneActivity = activity.flatMap(
            WatchDirectRidePhoneActivityV1.init(rawValue:)
        )
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schema, forKey: .schema)
        try values.encode(requestID, forKey: .requestID)
        try values.encode(accepted, forKey: .accepted)
        try values.encodeIfPresent(errorCode, forKey: .errorCode)
        try values.encodeIfPresent(phoneActivity, forKey: .phoneActivity)
        try values.encodeIfPresent(connectedYield, forKey: .connectedYield)
    }

    func validated() throws -> Self {
        guard schema == Self.schemaVersion,
              accepted ? errorCode == nil : errorCode?.isEmpty == false,
              errorCode?.utf8.count ?? 0 <= 64,
              phoneActivity == nil ||
                (!accepted && errorCode == Self.phoneBusyCode) else {
            throw WatchControllerContractError.invalidEnvelope
        }
        return self
    }

    func encoded() throws -> Data {
        try PropertyListEncoder().encode(validated())
    }

    static func decode(_ data: Data) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: data).validated()
    }
}

enum WatchDirectRidePreparationPolicyV1 {
    static func interactiveReleasePayloads(
        pending: [Data],
        inFlight: [Data],
        activated: Bool,
        reachable: Bool
    ) -> [Data] {
        guard activated, reachable else { return [] }
        var seen = Set<Data>()
        let candidates = Array(pending.prefix(16)) + Array(inFlight.prefix(16))
        return candidates.filter { payload in
            guard let request = try?
                    WatchDirectRidePreparationRequestV1.decode(payload),
                  request.operation == .release else { return false }
            return seen.insert(payload).inserted
        }
    }

    static func rejectionCode(
        requestedDeviceID: String,
        selectedDeviceID: String?,
        phoneNavigationActive: Bool,
        transferActive: Bool,
        administrationActive: Bool
    ) -> String? {
        rejection(
            requestedDeviceID: requestedDeviceID,
            selectedDeviceID: selectedDeviceID,
            phoneNavigationActive: phoneNavigationActive,
            phoneRecordingBlocksHandoff: false,
            transferActive: transferActive,
            administrationActive: administrationActive
        )?.code
    }

    /// iPhone navigation and iPhone's own recording both keep the Bicino and
    /// share the code every Watch build understands; the activity says which.
    /// Navigation wins when both hold, because a handback is about it.
    static func rejection(
        requestedDeviceID: String,
        selectedDeviceID: String?,
        phoneNavigationActive: Bool,
        phoneRecordingBlocksHandoff: Bool,
        transferActive: Bool,
        administrationActive: Bool
    ) -> (code: String, phoneActivity: WatchDirectRidePhoneActivityV1?)? {
        guard requestedDeviceID == selectedDeviceID else {
            return ("different_device", nil)
        }
        if phoneNavigationActive {
            return (WatchDirectRidePreparationResponseV1.phoneBusyCode, .navigation)
        }
        if phoneRecordingBlocksHandoff {
            return (WatchDirectRidePreparationResponseV1.phoneBusyCode, .recording)
        }
        guard !transferActive else { return ("device_transfer_active", nil) }
        guard !administrationActive else { return ("device_admin_active", nil) }
        return nil
    }

    static func releaseMatches(
        preparedDeviceID: String?,
        preparedPreparationID: UUID?,
        request: WatchDirectRidePreparationRequestV1
    ) -> Bool {
        request.operation == .release &&
            preparedDeviceID == request.deviceID &&
            preparedPreparationID == request.preparationID
    }
}

enum WatchDirectRidePreparationRestorationDecisionV1: Equatable, Sendable {
    case none
    case retain
    case release
}

/// Defers resolution of a restored prepare until navigation and HealthKit
/// workout recovery have both had a chance to restore direct-ride demand.
struct WatchDirectRidePreparationRestorationGateV1: Sendable {
    private(set) var isPending: Bool

    init(restoredOperation: WatchDirectRidePreparationOperationV1?) {
        isPending = restoredOperation == .prepare
    }

    mutating func complete(
        hasRecoveredDemand: Bool
    ) -> WatchDirectRidePreparationRestorationDecisionV1 {
        guard isPending else { return .none }
        isPending = false
        return hasRecoveredDemand ? .retain : .release
    }
}

struct WatchDeviceMetadataV1: Codable, Equatable, Sendable {
    static let schemaVersion = 1
    static let applicationContextKey = "watchDeviceMetadataV1"
    static let maximumDisplayValueBytes = 256
    static let maximumSystemValueBytes = 64

    let schema: Int
    let name: String
    let localizedModel: String
    let systemName: String
    let systemVersion: String

    init(
        name: String,
        localizedModel: String,
        systemName: String,
        systemVersion: String
    ) throws {
        schema = Self.schemaVersion
        self.name = try Self.validatedValue(
            name,
            maximumBytes: Self.maximumDisplayValueBytes
        )
        self.localizedModel = try Self.validatedValue(
            localizedModel,
            maximumBytes: Self.maximumDisplayValueBytes
        )
        self.systemName = try Self.validatedValue(
            systemName,
            maximumBytes: Self.maximumSystemValueBytes
        )
        self.systemVersion = try Self.validatedValue(
            systemVersion,
            maximumBytes: Self.maximumSystemValueBytes
        )
    }

    func validated() throws -> Self {
        guard schema == Self.schemaVersion else {
            throw WatchControllerContractError.invalidEnvelope
        }
        return try Self(
            name: name,
            localizedModel: localizedModel,
            systemName: systemName,
            systemVersion: systemVersion
        )
    }

    func encoded() throws -> Data {
        try PropertyListEncoder().encode(validated())
    }

    static func decode(_ data: Data) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: data).validated()
    }

    private static func validatedValue(
        _ value: String,
        maximumBytes: Int
    ) throws -> String {
        let normalized = value.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !normalized.isEmpty,
              normalized.lengthOfBytes(using: .utf8) <= maximumBytes else {
            throw WatchControllerContractError.invalidEnvelope
        }
        return normalized
    }
}

/// Identifies the iPhone-selected Bike Computer that direct Watch rides must
/// target. A versioned tombstone (`deviceID == nil`) is retained so changing
/// or removing the active device cannot make the Watch fall back to an
/// arbitrary enrolled credential.
struct WatchSelectedBikeComputerV1: Codable, Equatable, Sendable {
    static let schemaVersion = 1
    static let applicationContextKey = "watchSelectedBikeComputerV1"
    static let receiptContextKey = "watchAcceptedBikeComputerV1"

    let schema: Int
    let revision: UInt64
    let deviceID: String?

    init(revision: UInt64, deviceID: String?) throws {
        guard revision > 0 else {
            throw WatchControllerContractError.invalidEnvelope
        }
        let normalizedDeviceID = deviceID?.lowercased()
        if let normalizedDeviceID {
            guard normalizedDeviceID.count == 32,
                  normalizedDeviceID.utf8.allSatisfy({
                      ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
                  }) else {
                throw WatchControllerContractError.invalidDeviceID
            }
        }
        schema = Self.schemaVersion
        self.revision = revision
        self.deviceID = normalizedDeviceID
    }

    func validated() throws -> Self {
        guard schema == Self.schemaVersion else {
            throw WatchControllerContractError.invalidEnvelope
        }
        return try Self(revision: revision, deviceID: deviceID)
    }

    func encoded() throws -> Data {
        try PropertyListEncoder().encode(validated())
    }

    static func decode(_ data: Data) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: data).validated()
    }

    /// The paired Watch reports the selection it actually retained, including
    /// an explicit clear. Only the phone chooses a device. A restored phone can
    /// have a lower counter, or reuse a revision for a different selection.
    static func phoneSelection(
        deviceID: String?,
        current: Self?,
        watchReceipt: Data?
    ) throws -> Self {
        let receipt = watchReceipt.flatMap { try? decode($0) }
        let floor = max(current?.revision ?? 0, receipt?.revision ?? 0)
        if let current, current.deviceID == deviceID?.lowercased(),
           current.revision == floor,
           receipt?.revision != floor || receipt == current {
            return current
        }
        guard floor < UInt64.max else {
            throw WatchControllerContractError.invalidEnvelope
        }
        return try Self(revision: floor + 1, deviceID: deviceID)
    }

    func selects(_ credential: WatchControllerCredentialV1) -> Bool {
        deviceID == credential.deviceID
    }
}

/// A cached outgoing WCSession context is not proof a restored phone still
/// has it. Send a distinct update once per disagreement, even when the Watch
/// kept its selection. Repeated stale contexts from older phones must settle.
struct WatchSelectionReceiptPublisherV1 {
    private enum Mismatch: Equatable {
        case invalid
        case staleOrConflicting(WatchSelectedBikeComputerV1)
    }

    private var lastMismatch: Mismatch?

    mutating func publish(
        selection: WatchSelectedBikeComputerV1,
        received: [String: Any],
        outgoing: [String: Any],
        update: ([String: Any]) throws -> Void
    ) throws {
        typealias Selection = WatchSelectedBikeComputerV1
        let mismatch: Mismatch?
        if let value = received[Selection.applicationContextKey] {
            if let data = value as? Data, let incoming = try? Selection.decode(data) {
                mismatch = incoming == selection ? nil : .staleOrConflicting(incoming)
            } else {
                mismatch = .invalid
            }
        } else {
            mismatch = nil
        }
        let existing = (outgoing[Selection.receiptContextKey] as? Data)
            .flatMap { try? Selection.decode($0) }
        let needsReplay = mismatch != nil && mismatch != lastMismatch
        if existing != selection || needsReplay {
            var context = outgoing
            context[Selection.receiptContextKey] = try selection.encoded()
            if needsReplay {
                // A repeated payload can be coalesced by WatchConnectivity.
                context["watchSelectionReplayV1"] = UUID().uuidString
            }
            try update(context)
        }
        // Only suppress duplicates after WCSession accepts the update.
        lastMismatch = mismatch
    }
}

struct WatchControllerAvailabilityV1: Equatable, Sendable {
    var isSupported = false
    var isActivated = false
    var isPaired = false
    var isWatchAppInstalled = false
    var isReachable = false

    var canPerformLiveEnrollment: Bool {
        isSupported && isActivated && isPaired && isWatchAppInstalled &&
            isReachable
    }
}

struct PhoneWatchConnectivityStateV1: Equatable, Sendable {
    var isSupported = false
    var isActivated = false
    var activationFailed = false
    var isPaired = false
    var isWatchAppInstalled = false
    var isReachable = false
    var watchMetadata: WatchDeviceMetadataV1?
    var routeSyncSchemaVersion = 1
    var pendingControllerCleanupDeviceIDs: Set<String> = []

    var controllerAvailability: WatchControllerAvailabilityV1 {
        WatchControllerAvailabilityV1(
            isSupported: isSupported,
            isActivated: isActivated,
            isPaired: isPaired,
            isWatchAppInstalled: isWatchAppInstalled,
            isReachable: isReachable
        )
    }
}

enum WatchControllerAutomaticEnrollmentPolicyV1 {
    static func shouldStart(
        firmwareSupportsScopedController: Bool,
        deviceConnectedAndAuthenticated: Bool,
        controllerStatusKnown: Bool,
        hasController: Bool,
        operationInFlight: Bool,
        availability: WatchControllerAvailabilityV1
    ) -> Bool {
        firmwareSupportsScopedController &&
            deviceConnectedAndAuthenticated &&
            controllerStatusKnown &&
            !hasController &&
            !operationInFlight &&
            availability.canPerformLiveEnrollment
    }
}

extension Data {
    var watchControllerHex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
