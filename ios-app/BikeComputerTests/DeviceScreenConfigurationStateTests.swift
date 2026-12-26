import Foundation

@MainActor
private final class ScreenStateFixture {
    let defaults: UserDefaults
    let suite = "ScreenStateFixture.\(UUID().uuidString)"
    let controller: DeviceScreenConfigurationController
    var frames: [Data] = []
    var generation: UInt64 = 1

    init(
        autosaveDelayNanoseconds: UInt64 = 60_000_000_000,
        document: DeviceScreenConfigurationDocument = .legacyDefault
    ) {
        defaults = UserDefaults(suiteName: suite)!
        controller = DeviceScreenConfigurationController(
            defaults: defaults,
            autosaveDelayNanoseconds: autosaveDelayNanoseconds
        )
        connect()
        snapshot(document, revision: 1)
    }

    func close() {
        controller.disconnect(deviceID: "bike", generation: generation)
        defaults.removePersistentDomain(forName: suite)
    }

    func connect() {
        controller.connect(deviceID: "bike", generation: generation,
                           capabilities: .v1, maximumPlaintextWriteBytes: 512) {
            [weak self] frames, sent, _ in
            self?.frames = frames
            sent()
            return true
        }
    }

    func append(_ value: UInt32, to data: inout Data) {
        data.append(contentsOf: (0..<4).map {
            UInt8(truncatingIfNeeded: value >> ($0 * 8))
        })
    }

    func snapshot(_ document: DeviceScreenConfigurationDocument, revision: UInt32) {
        var frame = Data("SCDN".utf8)
        frame.append(frames[0][4..<8])
        append(revision, to: &frame)
        frame.append(contentsOf: [0, 1])
        frame.append(try! DeviceScreenConfigurationCodec.encode(document))
        controller.receive(frame, deviceID: "bike", generation: generation)
    }

    func acknowledgement(_ result: RideBLEScreenConfigurationResultV1, revision: UInt32) {
        let document = Data(frames.flatMap { $0.dropFirst(14) })
        var frame = Data("SCAK".utf8)
        frame.append(frames[0][4..<8])
        frame.append(result.rawValue)
        append(revision, to: &frame)
        append(DeviceScreenConfigurationCodec.documentCRC(document) ?? 0, to: &frame)
        controller.receive(frame, deviceID: "bike", generation: generation)
    }

    func rename(_ name: String) {
        var instance = controller.draft!.instances[0]
        instance.name = name
        controller.update(instance: instance)
    }

    func uploadedDocument() -> DeviceScreenConfigurationDocument {
        let document = Data(frames.flatMap { $0.dropFirst(14) })
        return try! DeviceScreenConfigurationCodec.decode(document)
    }
}

@MainActor
func testScreenOrderSetsStartupScreen() {
    do {
        let bike = ScreenStateFixture()
        defer { bike.close() }
        let controller = bike.controller
        let catalog = DeviceScreenCatalog(controller.draft!, capabilities: .v1,
                                          terrain: false, navigationTerrain: false)
        let speed = catalog.rows.first { $0.type == .speed }!
        let preview = catalog.moving(speed.id, to: 0)!
        precondition(preview.instances.first == speed && preview.defaultInstanceID == 4)
        precondition(controller.draft == catalog.source && !controller.hasUnsavedChanges)
        controller.move(speed.id, to: 0, in: catalog, deviceID: "other")
        precondition(!controller.hasUnsavedChanges)
        controller.move(speed.id, to: 0, in: catalog, deviceID: "bike")
        precondition(controller.draft == preview)
        controller.setEnabled(true, instanceID: speed.id)
        precondition(controller.draft?.defaultInstanceID == speed.id)
        controller.move(4, to: 2, in: catalog, deviceID: "bike")
        precondition(controller.draft?.defaultInstanceID == speed.id, "stale drag must not overwrite edits")
        controller.save()
        precondition(bike.uploadedDocument() == controller.draft)
        var limited = DeviceScreenConfigurationCapabilities.v1
        limited.maximumInstances = 6
        let full = DeviceScreenCatalog(controller.draft!, capabilities: limited,
                                       terrain: true, navigationTerrain: true)
        precondition(full.moving(full.rows.last!.id, to: 1) == nil)
        precondition(full.moving(4, to: 0)?.defaultInstanceID == 4)
        precondition(full.rows.filter { $0.type == .speed }.count == 1)
    }
    var legacy = DeviceScreenConfigurationDocument.legacyDefault
    legacy.defaultInstanceID = 1
    let fixture = ScreenStateFixture(document: legacy)
    defer { fixture.close() }
    let controller = fixture.controller
    precondition(controller.draft?.instances.map(\.id) == [1, 2, 5, 4, 3])
    precondition(controller.draft?.defaultInstanceID == 1)

    controller.move(fromOffsets: IndexSet(integer: 4), toOffset: 0)
    precondition(controller.draft?.instances.map(\.id) == [3, 1, 2, 5, 4])
    precondition(controller.draft?.defaultInstanceID == 3)

    controller.setEnabled(false, instanceID: 3)
    precondition(controller.draft?.defaultInstanceID == 1)
    controller.move(instanceID: 5, toPositionOf: 3, deviceID: "other bike")
    precondition(controller.draft?.instances.first?.id == 3)
    controller.move(instanceID: 5, toPositionOf: 3, deviceID: "bike")
    precondition(controller.draft?.instances.map(\.id) == [5, 3, 1, 2, 4])
    precondition(controller.draft?.defaultInstanceID == 5)
    controller.move(instanceID: 5, toPositionOf: 2, deviceID: "bike")
    precondition(controller.draft?.instances.map(\.id) == [3, 1, 2, 5, 4])
    precondition(controller.draft?.defaultInstanceID == 1)
    controller.setEnabled(true, instanceID: 3)
    precondition(controller.draft?.defaultInstanceID == 3)

    controller.save()
    let uploaded = fixture.uploadedDocument()
    precondition(uploaded.instances == controller.draft?.instances)
    precondition(uploaded.defaultInstanceID == 3)
}

@MainActor
func testScreenCleanReconnect() {
    let fixture = ScreenStateFixture()
    defer { fixture.close() }
    fixture.controller.disconnect(deviceID: "bike", generation: 1)
    fixture.generation = 2
    fixture.connect()
    var remote = DeviceScreenConfigurationDocument.legacyDefault
    remote.instances[0].name = "New device settings"
    fixture.snapshot(remote, revision: 2)
    assert(fixture.controller.draft == remote,
           "a clean device snapshot is not mistaken for unsaved edits on reconnect")
    assert(!fixture.controller.hasUnsavedChanges)
}

@MainActor
func testScreenEditsDuringReload() {
    let fixture = ScreenStateFixture()
    defer { fixture.close() }
    fixture.rename("Saved cache")
    fixture.controller.save()
    fixture.acknowledgement(.applied, revision: 2)
    fixture.controller.disconnect(deviceID: "bike", generation: 1)
    fixture.generation = 2
    fixture.connect()
    fixture.rename("Edited during reload")
    var remote = DeviceScreenConfigurationDocument.legacyDefault
    remote.instances[0].name = "Device latest"
    fixture.snapshot(remote, revision: 3)
    assert(fixture.controller.acknowledgedDocument == remote)
    assert(fixture.controller.draft?.instances[0].name == "Edited during reload",
           "a snapshot must retain edits made after its request")
    assert(fixture.controller.canSave)
}

@MainActor
func testScreenEditsDuringSave() {
    let fixture = ScreenStateFixture()
    defer { fixture.close() }
    fixture.rename("Submitted")
    fixture.controller.save()
    fixture.rename("Edited while saving")
    fixture.acknowledgement(.applied, revision: 2)
    assert(fixture.controller.acknowledgedDocument?.instances[0].name == "Submitted")
    assert(fixture.controller.draft?.instances[0].name == "Edited while saving",
           "an ACK must not discard edits made after submission")
    assert(fixture.controller.canSave)
}

@MainActor
func testScreenAutosaveCoalescesAndCoversMapProfiles() {
    let fixture = ScreenStateFixture()
    defer { fixture.close() }

    fixture.rename("First edit")
    fixture.rename("Latest edit")
    assert(fixture.controller.hasPendingAutosaveForTesting,
           "valid edits schedule one debounced autosave")
    fixture.controller.performPendingAutosaveForTesting()
    assert(fixture.controller.state == .saving)
    assert(fixture.uploadedDocument().instances[0].name == "Latest edit",
           "autosave submits the latest coalesced draft")

    var mapNavigation = fixture.controller.draft!.instances.first {
        $0.type == .mapPlusNavigation
    }!
    mapNavigation.mapProfile!.zoomLevel = 4
    fixture.controller.update(instance: mapNavigation)
    assert(!fixture.controller.hasPendingAutosaveForTesting,
           "edits wait while a save owns the transport")
    fixture.acknowledgement(.applied, revision: 2)
    assert(fixture.controller.hasPendingAutosaveForTesting,
           "an edit made during a save is queued after acknowledgement")
    fixture.controller.performPendingAutosaveForTesting()
    let uploadedMapNavigation = fixture.uploadedDocument().instances.first {
        $0.type == .mapPlusNavigation
    }
    assert(uploadedMapNavigation?.mapProfile?.zoomLevel == 4,
           "Map + Navigation settings participate in autosave")
    fixture.acknowledgement(.applied, revision: 3)

    var map = fixture.controller.draft!.instances.first { $0.type == .map }!
    map.mapProfile!.routeLineWidth = 12
    fixture.controller.update(instance: map)
    assert(fixture.controller.hasPendingAutosaveForTesting,
           "Map settings schedule autosave")
    fixture.controller.performPendingAutosaveForTesting()
    let uploadedMap = fixture.uploadedDocument().instances.first {
        $0.type == .map
    }
    assert(uploadedMap?.mapProfile?.routeLineWidth == 12,
           "Map settings participate in autosave")
}

@MainActor
func testScreenPendingConflictResolution() {
    let fixture = ScreenStateFixture()
    defer { fixture.close() }
    fixture.rename("Local edits")
    fixture.controller.save()
    fixture.acknowledgement(.conflict, revision: 2)
    fixture.controller.keepDraftAfterConflict()
    assert(fixture.controller.state == .conflict,
           "conflict choice waits until the authoritative revision has loaded")
    fixture.controller.reloadDeviceSettings()
    assert(fixture.controller.state == .conflict)
    var remote = DeviceScreenConfigurationDocument.legacyDefault
    remote.instances[0].name = "Remote edits"
    fixture.snapshot(remote, revision: 2)
    fixture.controller.reloadDeviceSettings()
    assert(fixture.controller.state == .ready)
    assert(fixture.controller.draft == remote)

    fixture.rename("Second save")
    fixture.controller.save()
    fixture.controller.reloadDeviceSettings()
    assert(fixture.controller.state == .saving,
           "Cancel Changes cannot reset a save still owned by the device")
    fixture.acknowledgement(.applied, revision: 3)
    assert(fixture.controller.state == .ready)
}
