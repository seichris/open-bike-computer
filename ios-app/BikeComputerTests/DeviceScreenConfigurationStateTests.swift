import CoreGraphics
import Foundation

@MainActor
private final class ScreenStateFixture {
    let defaults: UserDefaults
    let suite = "ScreenStateFixture.\(UUID().uuidString)"
    let controller: DeviceScreenConfigurationController
    var frames: [Data] = []
    var generation: UInt64 = 1
    let capabilities: DeviceScreenConfigurationCapabilities

    init(
        autosaveDelayNanoseconds: UInt64 = 60_000_000_000,
        document: DeviceScreenConfigurationDocument = .legacyDefault,
        capabilities: DeviceScreenConfigurationCapabilities = .v1
    ) {
        self.capabilities = capabilities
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
                           capabilities: capabilities, maximumPlaintextWriteBytes: 512) {
            [weak self] frames, sent, _ in
            self?.frames = frames
            sent()
            return true
        }
    }

    func reconnect() {
        controller.disconnect(deviceID: "bike", generation: generation)
        generation += 1
        connect()
    }

    /// The rows as Settings shows them now.
    var catalog: DeviceScreenCatalog {
        DeviceScreenCatalog(controller.draft!, capabilities: capabilities, terrain: true,
                            navigationTerrain: true, order: controller.displayOrder)
    }

    func turnOn(_ screen: DeviceScreenInstance) -> Bool {
        var screen = screen
        screen.enabled = true
        return controller.insert(screen, in: catalog, deviceID: "bike")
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
func testScreenPreviewsUseNoSlotUntilChanged() {
    var document = DeviceScreenConfigurationDocument.legacyDefault
    document.instances.append(.defaults(id: 12, type: .music))
    let bike = ScreenStateFixture(document: document)
    defer { bike.close() }
    let controller = bike.controller
    func storedIDs() -> [UInt32] { controller.draft!.instances.map(\.id) }
    func shownIDs() -> [UInt32] { bike.catalog.rows.map(\.id) }

    controller.remove(instanceID: 12)
    let shown = bike.catalog
    let last = shown.rows.last!
    let clock = shown.rows.first { $0.type == .clock }!
    precondition(bike.turnOn(last))
    precondition(storedIDs() == [4, 3, 1, 2, 5, last.id], "only the screen that was turned on is stored")
    precondition(!controller.draft!.instances.contains { $0.type == .music }, "a deleted Music screen stays deleted")
    precondition(shownIDs() == shown.rows.map(\.id), "a screen stays in place when it is turned on")

    precondition(bike.turnOn(clock))
    precondition(storedIDs() == [4, 3, 1, 2, 5, clock.id, last.id], "the device order follows the displayed order")
    precondition(shownIDs() == shown.rows.map(\.id))

    // Move a stored screen past off rows, then back over one off row.
    let clockRow = shownIDs().firstIndex(of: clock.id)!
    controller.move(4, to: clockRow - 1, in: bike.catalog, deviceID: "bike")
    precondition(storedIDs() == [3, 1, 2, 5, 4, clock.id, last.id], "passed previews are not stored")
    precondition(shownIDs().firstIndex(of: 4) == clockRow - 1, "a moved screen stays where it was dropped")
    precondition(controller.draft?.defaultInstanceID == 3)
    let stored = controller.draft
    controller.move(4, to: clockRow - 2, in: bike.catalog, deviceID: "bike")
    precondition(controller.draft == stored && shownIDs().firstIndex(of: 4) == clockRow - 2,
                 "moving over an off row changes the display only")

    controller.save()
    precondition(bike.uploadedDocument() == stored)
    bike.acknowledgement(.applied, revision: 2)
    let beforeReconnect = shownIDs()
    bike.reconnect()
    bike.snapshot(stored!, revision: 2)
    precondition(shownIDs() == beforeReconnect, "a reconnect keeps the displayed order")

    // A new screen from elsewhere does not disturb the rows around it.
    try! controller.duplicate(instanceID: 5)
    let copy = storedIDs()[storedIDs().firstIndex(of: 5)! + 1]
    precondition(shownIDs().filter { $0 != copy } == beforeReconnect)
    precondition(bike.catalog.rows.filter { bike.catalog.isStored($0.id) }.map(\.id) == storedIDs())
}

@MainActor
func testScreenPreviewsNearCapacity() {
    var capabilities = DeviceScreenConfigurationCapabilities.v1
    capabilities.maximumInstances = 6
    let bike = ScreenStateFixture(capabilities: capabilities)
    defer { bike.close() }
    let controller = bike.controller
    let shown = bike.catalog
    let last = shown.rows.last!
    precondition(shown.rows.count > shown.limit + 1)
    precondition(bike.turnOn(last), "the last free slot goes to the screen that was turned on")
    precondition(controller.draft?.instances.map(\.id) == [4, 3, 1, 2, 5, last.id])
    precondition(bike.catalog.rows.map(\.id) == shown.rows.map(\.id))

    let full = controller.draft
    let preview = bike.catalog.rows.first { !bike.catalog.isStored($0.id) }!
    precondition(!bike.catalog.isAvailable(preview.id) && !bike.turnOn(preview))
    precondition(bike.catalog.moving(preview.id, to: 0) == nil)
    precondition(controller.draft == full, "a full device is left alone")

    let end = shown.rows.count - 1
    controller.move(4, to: end, in: bike.catalog, deviceID: "bike")
    precondition(controller.draft?.instances.map(\.id) == [3, 1, 2, 5, last.id, 4],
                 "stored screens still move anywhere, including past the slot limit")
    precondition(bike.catalog.rows.last?.id == 4 && controller.canSave)
}

@MainActor
func testOpenScreenEditorFollowsNewSettings() {
    let bike = ScreenStateFixture()
    defer { bike.close() }
    let controller = bike.controller
    let opened = bike.catalog
    var speed = opened.rows.first { $0.type == .speed }!
    speed.name = "My speed"
    let map = opened.rows.first { $0.id == 1 }!
    func target(_ screen: DeviceScreenInstance, _ deviceID: String = "bike") -> DeviceScreenEditTarget {
        controller.editTarget(for: screen, in: opened, deviceID: deviceID)
    }
    precondition(target(speed) == .preview(opened.rows.first { $0.id == speed.id }!))
    precondition(target(map) == .stored(map))
    precondition(target(map, "other") == .gone, "another device can use the same screen IDs")
    precondition(!controller.edit(speed, in: opened, deviceID: "other") && !controller.hasUnsavedChanges)

    // No cached settings yet: wait for them instead of dropping an edit.
    bike.reconnect()
    precondition(controller.draft == nil && target(speed) == .waiting(nil))
    precondition(!controller.edit(speed, in: opened, deviceID: "bike"))
    var remote = DeviceScreenConfigurationDocument.legacyDefault
    remote.instances[0].name = "Changed elsewhere"
    remote.instances.swapAt(1, 2)
    bike.snapshot(remote, revision: 2)
    precondition(controller.edit(speed, in: opened, deviceID: "bike"), "the first edit survives new settings")
    precondition(controller.draft?.instances == remote.instances + [speed], "other screens keep their new settings")

    // The cache is older than the device. An edit must not write it back.
    controller.save()
    bike.acknowledgement(.applied, revision: 3)
    bike.reconnect()
    let cached = controller.draft
    precondition(target(speed) == .waiting(speed) && !target(speed).isEditable)
    precondition(!controller.edit(speed, in: opened, deviceID: "bike") && controller.draft == cached)

    // The device now has its own Speed screen, and Map is gone.
    remote.instances.removeAll { $0.id == map.id }
    remote.instances.append(.defaults(id: 77, type: .speed))
    bike.snapshot(remote, revision: 4)
    for screen in [speed, map] {
        precondition(target(screen) == .gone && !controller.edit(screen, in: opened, deviceID: "bike"))
    }
    precondition(controller.draft == remote, "no duplicate or deleted screen comes back")

    // The same ID now belongs to a different screen.
    remote.instances[remote.instances.count - 1] = .defaults(id: speed.id, type: .clock)
    bike.reconnect()
    bike.snapshot(remote, revision: 5)
    precondition(target(speed) == .gone && !controller.edit(speed, in: opened, deviceID: "bike"))
    precondition(controller.draft == remote, "an edit never lands on another screen")

    // Unsaved edits are kept through a reconnect, so editing can go on.
    bike.rename("Unsaved")
    bike.reconnect()
    let first = controller.draft!.instances[0]
    precondition(controller.state == .loading && target(first) == .stored(first))

    // After a failed load the cached settings can be edited. Trying again must
    // not drop that edit.
    controller.disconnect(deviceID: "bike", generation: bike.generation)
    controller.markLegacyUnsupported()
    bike.connect()
    controller.expirePendingRequestForTesting()
    var edited = controller.draft!.instances[0]
    edited.name = "After a failed load"
    precondition(controller.edit(edited, in: opened, deviceID: "bike"))
    controller.retry()
    precondition(target(edited) == .stored(edited), "the edit is kept, so editing can go on")
    bike.snapshot(remote, revision: 6)
    precondition(controller.draft?.instances[0] == edited && controller.canSave)
}

@MainActor
func testScreenDragAcrossUnevenRows() {
    let catalog = DeviceScreenCatalog(.legacyDefault, capabilities: .v1, terrain: false, navigationTerrain: false)
    let count = catalog.rows.count
    func geometry(_ heights: [CGFloat], width: CGFloat = 350) -> DeviceScreenRowGeometry {
        var geometry = DeviceScreenRowGeometry()
        var top: CGFloat = 0
        for (row, height) in zip(catalog.rows, heights) {
            geometry.frames[row.id] = CGRect(x: 0, y: top, width: width, height: height)
            geometry.switches[row.id] = CGRect(x: width - 60, y: top, width: 50, height: height)
            top += height
        }
        return geometry
    }
    /// Drags one row in a straight line and returns each slot it enters.
    func slots(_ geometry: DeviceScreenRowGeometry, row: Int, by end: CGSize,
               columns: Int = 1, spacing: CGFloat = 0) -> [Int] {
        var visited: [Int] = []
        for step in 0...2_000 {
            let part = CGFloat(step) / 2_000
            let slot = geometry.slot(holding: catalog.rows[row].id,
                movedBy: CGSize(width: end.width * part, height: end.height * part),
                in: catalog, columns: columns, spacing: spacing)!
            if visited.last != slot { visited.append(slot) }
        }
        return visited
    }

    // Large text wraps some rows, so short and tall rows are mixed.
    let heights = catalog.rows.indices.map { $0.isMultiple(of: 2) ? CGFloat(64) : 210 }
    let mixed = geometry(heights)
    let total = heights.reduce(0, +)
    for row in catalog.rows.indices {
        precondition(slots(mixed, row: row, by: CGSize(width: 0, height: total)) == Array(row..<count),
                     "dragging down enters each slot once")
        precondition(slots(mixed, row: row, by: CGSize(width: 0, height: -total)) == Array((0...row).reversed()),
                     "dragging up enters each slot once")
        for end in [CGSize(width: 0, height: total), CGSize(width: 182, height: total),
                    CGSize(width: -182, height: -total)] {
            let grid = slots(geometry(heights, width: 170), row: row, by: end, columns: 2, spacing: 12)
            precondition(Set(grid).count == grid.count, "a straight drag never returns to an earlier slot")
        }
    }
    precondition(slots(geometry(heights, width: 170), row: 0, by: CGSize(width: 182, height: 0),
                       columns: 2, spacing: 12) == [0, 1])
    var partial = mixed
    partial.frames[catalog.rows.last!.id] = nil
    precondition(slots(partial, row: 0, by: CGSize(width: 0, height: total * 2)).last == count - 1,
                 "a row that was never on screen can still be passed")

    // Holds leave switches and rows without a free slot alone.
    var capabilities = DeviceScreenConfigurationCapabilities.v1
    capabilities.maximumInstances = 5
    let full = DeviceScreenCatalog(.legacyDefault, capabilities: capabilities, terrain: false, navigationTerrain: false)
    let lastStored = full.rows[4].id
    let stored = CGPoint(x: 40, y: mixed.frames[lastStored]!.maxY - 2)
    let unavailable = CGPoint(x: 40, y: stored.y + 4)
    let toggle = CGPoint(x: 310, y: stored.y)
    precondition(mixed.holdableRow(at: stored, in: full) == lastStored)
    precondition(mixed.holdableRow(at: unavailable, in: full) == nil)
    precondition(mixed.holdableRow(at: toggle, in: full) == nil)
    precondition(mixed.canHold(lastStored, at: stored, in: full))
    precondition(!mixed.canHold(lastStored, at: unavailable, in: full), "drift onto an unavailable row")
    precondition(!mixed.canHold(lastStored, at: toggle, in: full), "drift onto a switch")
    precondition(mixed.canHold(lastStored, at: CGPoint(x: 40, y: mixed.frames[lastStored]!.minY - 2), in: full),
                 "drift onto a movable neighbor keeps the row that was touched")
    precondition(!mixed.canHold(full.rows[5].id, at: stored, in: full))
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
