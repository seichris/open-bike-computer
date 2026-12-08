import Foundation

// World Radio was removed from the iPhone app. Its screen type, CAP2 bit and
// request magic stay in the shared contract for installed firmware. These
// tests pin that the app keeps decoding radio documents but never offers the
// screen again, and that a radio-enabled configuration stays usable.

private nonisolated final class RadioTestRequestIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt32 = 1

    func next() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        defer { value += 1 }
        return value
    }
}

private func radioTestUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
    let bytes = Array(data)
    return (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << ($1 * 8) }
}

private func radioTestAppendUInt32LE(_ value: UInt32, to data: inout Data) {
    data.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
}

private func radioTestDownloadFrames(requestID: UInt32, revision: UInt32, document: Data) -> [Data] {
    let payloadBytes = 17
    let count = (document.count + payloadBytes - 1) / payloadBytes
    return (0..<count).map { index in
        var frame = Data(RideBLEGeneratedProtocolV1.screenConfigurationDownloadMagic.utf8)
        radioTestAppendUInt32LE(requestID, to: &frame)
        radioTestAppendUInt32LE(revision, to: &frame)
        frame.append(UInt8(index))
        frame.append(UInt8(count))
        let lower = index * payloadBytes
        frame.append(document.subdata(in: lower..<min(document.count, lower + payloadBytes)))
        return frame
    }
}

private func instance(
    _ id: UInt32,
    _ type: ConfiguredDeviceScreenType,
    enabled: Bool = true,
    name: String? = nil
) -> DeviceScreenInstance {
    var value = DeviceScreenInstance.defaults(id: id, type: type, name: name)
    value.enabled = enabled
    return value
}

func runWorldRadioRetirementModelTests() {
    precondition(ConfiguredDeviceScreenType.worldRadio.rawValue == 5,
                 "the radio screen keeps its wire value; it is never repurposed")
    precondition(ConfiguredDeviceScreenType.allCases.filter { $0.isRetiredFromApp } == [.worldRadio],
                 "only World Radio is retired")
    let addable = DeviceScreenConfigurationCapabilities.v1.addableScreenTypes
    precondition(!addable.contains(.worldRadio), "Add Screen never offers World Radio")
    precondition(addable == ConfiguredDeviceScreenType.allCases.filter { $0 != .worldRadio },
                 "every other supported screen stays addable")

    // Installed firmware may still hold radio documents; they must decode.
    let radioOnly = DeviceScreenConfigurationDocument(
        defaultInstanceID: 6,
        instances: [instance(6, .worldRadio)]
    )
    let encodedRadio = try! DeviceScreenConfigurationCodec.encode(radioOnly)
    precondition((try? DeviceScreenConfigurationCodec.decode(encodedRadio)) == radioOnly,
                 "radio documents still decode for wire compatibility")

    // A radio default moves to a remaining screen; others keep their settings.
    var namedMap = instance(1, .map, name: "Commute map")
    namedMap.mapProfile?.zoomLevel = 5
    let mixed = DeviceScreenConfigurationDocument(
        defaultInstanceID: 6,
        instances: [
            instance(6, .worldRadio),
            namedMap,
            instance(3, .rideStats, enabled: false),
            instance(9, .worldRadio, enabled: false, name: "Radio 2"),
        ]
    )
    let retiredMixed = mixed.retiringAppRemovedScreens()
    precondition(retiredMixed.instances == [namedMap, instance(3, .rideStats, enabled: false)],
                 "radio screens are removed and the rest keep order, names, settings and state")
    precondition(retiredMixed.defaultInstanceID == 1,
                 "a radio default falls back to the first enabled remaining screen")
    precondition((try? DeviceScreenConfigurationCodec.encode(retiredMixed)) != nil,
                 "the retired document is valid to save")

    // Radio as the only enabled screen: the first remaining one is turned on.
    let onlyRadioEnabled = DeviceScreenConfigurationDocument(
        defaultInstanceID: 6,
        instances: [instance(6, .worldRadio), instance(2, .navigation, enabled: false)]
    )
    let retiredOnlyEnabled = onlyRadioEnabled.retiringAppRemovedScreens()
    precondition(retiredOnlyEnabled.instances == [instance(2, .navigation)] &&
                 retiredOnlyEnabled.defaultInstanceID == 2,
                 "a configuration with only radio enabled stays usable")

    // Radio was the only screen: the supported legacy screens come back.
    var productionCapabilities = DeviceScreenConfigurationCapabilities.v1
    productionCapabilities.supportedScreenTypes &= ~ConfiguredDeviceScreenType.batteryStatus.bit
    let restored = radioOnly.retiringAppRemovedScreens(capabilities: productionCapabilities)
    precondition(restored.instances.map { $0.type } == [.mapPlusNavigation, .rideStats, .map, .navigation],
                 "a radio-only configuration restores the supported default screens")
    precondition(restored.defaultInstanceID == DeviceScreenConfigurationDocument.legacyDefault.defaultInstanceID)
    precondition((try? DeviceScreenConfigurationCodec.encode(restored, capabilities: productionCapabilities)) != nil)

    var limitedCapabilities = DeviceScreenConfigurationCapabilities.v1
    limitedCapabilities.maximumInstances = 1
    let singleDefault = radioOnly.retiringAppRemovedScreens(capabilities: limitedCapabilities)
    precondition(singleDefault.instances.count == 1)
    precondition((try? DeviceScreenConfigurationCodec.encode(singleDefault, capabilities: limitedCapabilities)) != nil)

    limitedCapabilities.supportedScreenTypes = ConfiguredDeviceScreenType.speed.bit
    let speedFallback = radioOnly.retiringAppRemovedScreens(capabilities: limitedCapabilities)
    precondition(speedFallback.instances.map(\.type) == [.speed])
    precondition((try? DeviceScreenConfigurationCodec.encode(speedFallback, capabilities: limitedCapabilities)) != nil)

    let unchanged = DeviceScreenConfigurationDocument.legacyDefault
    precondition(unchanged.retiringAppRemovedScreens() == unchanged,
                 "documents without radio are left exactly as they are")
}

func runWorldRadioRetirementControllerTests() {
    let suite = "world-radio-retirement-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let requestIDs = RadioTestRequestIDs()
    let controller = DeviceScreenConfigurationController(defaults: defaults)
    controller.setRequestIDGeneratorForTesting(DeviceScreenInstanceIDGenerator {
        requestIDs.next()
    })
    var batches: [[Data]] = []
    controller.connect(
        deviceID: "radio-device",
        generation: 1,
        capabilities: .v1,
        maximumPlaintextWriteBytes: 40,
        sendFrames: { frames, sent, _ in
            batches.append(frames)
            sent()
            return true
        }
    )
    guard let request = batches.first?.first else {
        preconditionFailure("controller should request a snapshot")
    }
    let requestID = radioTestUInt32LE(request, at: 4)
    let deviceDocument = DeviceScreenConfigurationDocument(
        defaultInstanceID: 6,
        instances: [instance(6, .worldRadio), instance(4, .mapPlusNavigation), instance(3, .rideStats)]
    )
    let encoded = try! DeviceScreenConfigurationCodec.encode(deviceDocument)
    for frame in radioTestDownloadFrames(requestID: requestID, revision: 3, document: encoded) {
        controller.receive(frame, deviceID: "radio-device", generation: 1)
    }
    precondition(controller.state == .ready, "a radio document from firmware still loads")
    precondition(controller.acknowledgedDocument == deviceDocument,
                 "the device's document is acknowledged as received")
    guard let draft = controller.draft else { preconditionFailure("a draft should be editable") }
    precondition(!draft.instances.contains { $0.type == .worldRadio },
                 "the editable screens never show World Radio")
    precondition(draft.instances.map { $0.id } == [4, 3] && draft.defaultInstanceID == 4,
                 "the remaining screens keep their order and the default moves off radio")
    precondition(controller.hasPendingAutosaveForTesting,
                 "the device copy is updated through the normal autosave")

    batches.removeAll()
    controller.performPendingAutosaveForTesting()
    precondition(controller.state == .saving, "the retired document is uploaded")
    guard let upload = batches.first else { preconditionFailure("save should enqueue chunks") }
    let uploaded = Data(upload.flatMap { $0.dropFirst(14) })
    let decoded = try! DeviceScreenConfigurationCodec.decode(uploaded)
    precondition(decoded == draft, "the uploaded document is the retired draft")

    do {
        try controller.add(type: .worldRadio, after: nil)
        preconditionFailure("World Radio cannot be added")
    } catch {
        precondition(error as? DeviceScreenConfigurationValidationError == .unsupportedType)
    }
}

/// The phone-side player, directory client and BLE status path stay deleted.
func runWorldRadioSourceGuardTests() {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let app = root.appendingPathComponent("ios-app/BikeComputer", isDirectory: true)
    precondition(FileManager.default.fileExists(atPath: app.path),
                 "run from the repository root")
    for removed in [
        "BikeComputer/Services/WorldRadioService.swift",
        "BikeComputer/Models/WorldRadioProtocol.swift",
    ] {
        precondition(!FileManager.default.fileExists(atPath: app.appendingPathComponent(removed).path),
                     "\(removed) stays removed")
    }
    let forbidden = [
        "WorldRadioService", "WorldRadioStatus", "WorldRadioRequest(",
        "onWorldRadioRequest", "sendWorldRadioStatus", "radio-browser",
    ]
    guard let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil) else {
        preconditionFailure("app sources should be readable")
    }
    var checked = 0
    for case let file as URL in files where file.pathExtension == "swift" {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
        checked += 1
        for token in forbidden where text.contains(token) {
            preconditionFailure("\(file.lastPathComponent) brings back World Radio (\(token))")
        }
    }
    precondition(checked > 100, "the source guard scanned the app")
}

@main
@MainActor
struct WorldRadioTestRunner {
    static func main() {
        runWorldRadioRetirementModelTests()
        runWorldRadioRetirementControllerTests()
        runWorldRadioSourceGuardTests()
        print("World Radio retirement tests passed")
    }
}
