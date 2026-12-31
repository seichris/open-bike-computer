import Foundation

private final class ScreenConfigurationRequestIDSource: @unchecked Sendable {
    private let lock = NSLock()
    private var nextValue: UInt32 = 1

    func next() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        let value = nextValue
        nextValue += 1
        return value
    }
}

private func screenConfigurationDownloadFrames(
    requestID: UInt32,
    revision: UInt32,
    document: Data,
    payloadBytes: Int = 17
) -> [Data] {
    let count = (document.count + payloadBytes - 1) / payloadBytes
    return (0..<count).map { index in
        var frame = Data(
            RideBLEGeneratedProtocolV1.screenConfigurationDownloadMagic.utf8
        )
        appendUInt32LE(requestID, to: &frame)
        appendUInt32LE(revision, to: &frame)
        frame.append(UInt8(index))
        frame.append(UInt8(count))
        let lower = index * payloadBytes
        frame.append(document.subdata(
            in: lower..<min(document.count, lower + payloadBytes)
        ))
        return frame
    }
}

private func screenConfigurationAcknowledgement(
    requestID: UInt32,
    result: RideBLEScreenConfigurationResultV1,
    revision: UInt32,
    documentCRC: UInt32
) -> Data {
    var frame = Data(
        RideBLEGeneratedProtocolV1
            .screenConfigurationAcknowledgementMagic.utf8
    )
    appendUInt32LE(requestID, to: &frame)
    frame.append(result.rawValue)
    appendUInt32LE(revision, to: &frame)
    appendUInt32LE(documentCRC, to: &frame)
    return frame
}

func testDeviceScreenConfigurationCodecAndValidation() {
    assert(
        !DeviceScreenSettingsTransportPolicy.usesLegacySettings(
            supportsScreenConfiguration: true
        ),
        "negotiated screen documents suppress legacy profile and screen writes"
    )
    assert(
        DeviceScreenSettingsTransportPolicy.usesLegacySettings(
            supportsScreenConfiguration: false
        ),
        "older firmware continues receiving legacy screen settings"
    )
    let capabilityValue = Data([
        1, 16, 24, 7,
        0x3f, 0, 0, 0,
        0xff, 0xff, 0x01, 0,
        0x00, 0x10,
    ])
    // Freeze the original device's mask instead of comparing it to the
    // app's expanding set of known widgets. iOS 26 is an OS version, not
    // proof that a connected device has native-zone firmware.
    let legacyCapabilities = DeviceScreenConfigurationCapabilities(
        schemaVersion: 1,
        maximumInstances: 16,
        maximumNameBytes: 24,
        rideStatsSlotCount: 7,
        supportedScreenTypes: 0x3f,
        supportedRideStatsWidgets: 0x0001_ffff,
        maximumDocumentBytes: 4096
    )
    assertEqual(
        DeviceScreenConfigurationCapabilities(tlvValue: capabilityValue),
        legacyCapabilities,
        "legacy screen capability TLV retains its exact limits and mask"
    )
    // Development firmware with native zones and every screen type,
    // including Elevation (bit 6).
    let zoneCapabilityValue = Data([
        1, 16, 24, 7,
        0x7f, 0, 0, 0,
        0xff, 0xff, 0x3f, 0,
        0x00, 0x10,
    ])
    guard let zoneCapabilities = DeviceScreenConfigurationCapabilities(
        tlvValue: zoneCapabilityValue
    ) else {
        assert(false, "native-zone screen capability TLV must decode")
        return
    }
    assertEqual(
        zoneCapabilities.supportedScreenTypes,
        0x7f,
        "native-zone firmware with Elevation (bit 6) does not advertise Nearby (bit 7)"
    )
    assert(
        !legacyCapabilities.supports(.nearby) &&
            !zoneCapabilities.supports(.nearby),
        "older screen capability masks keep Nearby unavailable"
    )
    for widget in RideStatsWidget.allCases {
        assertEqual(
            legacyCapabilities.supports(widget),
            widget.rawValue <= 16,
            "legacy firmware advertises only the original append-only widget IDs"
        )
        assert(zoneCapabilities.supports(widget),
               "native-zone firmware advertises every current widget ID")
    }
    for widget in [RideStatsWidget.powerZone, .heartRateZoneTime,
                   .powerZoneTime, .heartRateZoneRange, .powerZoneRange] {
        var zoneScreen = DeviceScreenInstance.defaults(id: 1, type: .rideStats)
        var slots = Array(repeating: RideStatsWidget.empty,
                          count: RideStatsLayout.slotCount)
        slots[0] = widget
        zoneScreen.rideStatsLayout = RideStatsLayout(slots: slots)
        let zoneDocument = DeviceScreenConfigurationDocument(
            defaultInstanceID: 1, instances: [zoneScreen]
        )
        assert(
            (try? DeviceScreenConfigurationCodec.encode(
                zoneDocument, capabilities: legacyCapabilities
            )) == nil,
            "new zone widgets are rejected for older or production firmware"
        )
        assert(
            (try? DeviceScreenConfigurationCodec.encode(
                zoneDocument, capabilities: zoneCapabilities
            )) != nil,
            "updated app can configure negotiated zone widgets without an OS-27 dependency"
        )
    }
    assert(
        DeviceScreenConfigurationCapabilities(
            tlvValue: capabilityValue.dropLast()
        ) == nil,
        "screen capability TLV rejects the wrong length"
    )
    let newMap = DeviceScreenInstance.defaults(id: 1, type: .map)
    let newNavigation = DeviceScreenInstance.defaults(id: 2, type: .mapPlusNavigation)
    do {
        var peer = DeviceScreenConfigurationCapabilities.v1
        peer.applyMapFeatures(RideBLEGeneratedProtocolV1.extendedMap3DDetailsFeature)
        assert(peer.supportsMap3DDetails, "CAP2 advertises per-screen details")
        let duplicate = DeviceScreenInstance.defaults(id: 3, type: .map)
        let original = DeviceScreenConfigurationDocument(
            defaultInstanceID: 1, instances: [newMap, newNavigation, duplicate]
        )
        let previous = try DeviceScreenConfigurationCodec.encode(original)
        var edited = try DeviceScreenConfigurationCodec.decode(previous)
        assert(edited.instances.allSatisfy { $0.mapProfile?.shows3DMapDetails == true },
               "existing screen documents default to details on")
        edited.instances[0].mapProfile?.shows3DMapDetails = false
        edited.instances[1].mapProfile?.shows3DMapDetails = false
        let bytes = try DeviceScreenConfigurationCodec.encode(edited)
        assertEqual(bytes.count, previous.count, "details do not extend the payload")
        let saved = try DeviceScreenConfigurationCodec.decode(bytes)
        assertEqual(saved, edited, "both settings survive a round trip")
        assertEqual(saved.instances[2], duplicate, "the second Map stays independent")
        assertEqual(saved.instances[1].mapProfile?.buildings3DEnabled,
                    newNavigation.mapProfile?.buildings3DEnabled, "3D Buildings is independent")
        var nearbyProfile = DeviceScreenMapProfile()
        nearbyProfile.shows3DMapDetails = false
        assert(!nearbyProfile.isValid(for: .nearby), "Nearby cannot set map details")
        peer.applyMapFeatures(0)
        assert(!peer.supportsMap3DDetails, "reconnecting to older firmware hides the control")
        assert((try? DeviceScreenConfigurationCodec.encode(saved, capabilities: peer)) == nil,
               "never send the opt-out to older firmware")
        assertEqual(saved.instances[0].mapProfile?.supported(by: peer), newMap.mapProfile,
                    "an unsupported peer gets its original visibility mask")
        edited.instances[0].mapProfile?.shows3DMapDetails = true
        edited.instances[1].mapProfile?.shows3DMapDetails = true
        assertEqual(edited, original, "restoring details leaves all other layers untouched")
    } catch {
        assert(false, "3D Map Details round trip failed: \(error)")
    }
    assertEqual(newMap.mapProfile?.routeLineWidth, 15, "new Map route width")
    assertEqual(newMap.mapProfile?.zoomLevel, 3, "new Map zoom stays unchanged")
    assertEqual(newNavigation.mapProfile?.routeLineWidth, 15, "new Map + Navigation route width")
    assertEqual(newNavigation.mapProfile?.zoomLevel, 2, "new Map + Navigation zoom")
    assertEqual(DeviceScreenMapProfile.nearbyDefault.routeLineWidth, 4, "Nearby keeps its own default")
    var profile = DeviceScreenMapProfile.mapDefault
    profile.visibilityMask |= DeviceScreenMapProfile.contoursVisibilityMask
    profile.labelDensity = 3
    profile.visibilityMask &= ~UInt32(1 << 8)
    let originalProfile = profile
    profile.shows3DTerrain = true
    assert(profile.isValid(for: .map))
    assert(profile.isValid(for: .mapPlusNavigation), "navigation accepts 3D terrain")
    profile.visibilityMask |= 1 << 16
    assert(!profile.isValid(for: .mapPlusNavigation), "navigation rejects other terrain styles")
    profile.shows3DTerrain = false
    assertEqual(profile, originalProfile, "3D round trip preserves layers and labels")
    let document = DeviceScreenConfigurationDocument.legacyDefault
    guard let encoded = try? DeviceScreenConfigurationCodec.encode(document),
          let decoded = try? DeviceScreenConfigurationCodec.decode(encoded) else {
        assert(false, "default screen configuration should encode and decode")
        return
    }
    assertEqual(decoded, document, "screen configuration binary round trip")
    var contourMap = DeviceScreenInstance.defaults(id: 9, type: .map)
    contourMap.mapProfile?.visibilityMask |=
        DeviceScreenMapProfile.contoursVisibilityMask
    let contourDocument = DeviceScreenConfigurationDocument(
        defaultInstanceID: 9,
        instances: [contourMap]
    )
    assertEqual(
        try? DeviceScreenConfigurationCodec.decode(
            DeviceScreenConfigurationCodec.encode(contourDocument)
        ),
        contourDocument,
        "topographic contour visibility survives the screen document round trip"
    )
    assert(
        DeviceScreenMapProfile.mapDefault.visibilityMask &
            DeviceScreenMapProfile.contoursVisibilityMask == 0,
        "topographic contours default off until an active map proves support"
    )
    assertEqual(
        DeviceScreenMapProfile.mapDefault.visibilityMask &
            DeviceScreenMapProfile.poiVisibilityMask,
        DeviceScreenMapProfile.poiVisibilityMask,
        "new ordinary Map instances include all five POI categories"
    )
    assertEqual(
        DeviceScreenMapProfile.poiVisibilityMask &
            DeviceScreenMapProfile.terrainVisibilityMask,
        0,
        "POI visibility never enables diagnostic terrain layers"
    )
    assertEqual(
        DeviceScreenMapProfile.mapPlusNavigationDefault.visibilityMask &
            DeviceScreenMapProfile.poiVisibilityMask,
        0,
        "new navigation instances remain uncluttered by POIs"
    )
    var nearby = DeviceScreenInstance.defaults(id: 7, type: .nearby)
    nearby.mapProfile?.visibilityMask |=
        DeviceScreenMapProfile.contoursVisibilityMask
    let nearbyDocument = DeviceScreenConfigurationDocument(
        defaultInstanceID: 7,
        instances: [nearby]
    )
    let nearbyCapabilities = DeviceScreenConfigurationCapabilities.v1
    var terrain = DeviceScreenMapProfile.mapDefault
    terrain.visibilityMask |= 0xc000 | DeviceScreenMapProfile.contoursVisibilityMask
    assert(!terrain.shows3DTerrain, "legacy relief styles do not imply 3D Terrain")
    let otherLayers = terrain.visibilityMask & ~DeviceScreenMapProfile.terrainVisibilityMask
    terrain.shows3DTerrain = true
    assertEqual(terrain.visibilityMask, otherLayers | DeviceScreenMapProfile.terrain3DVisibilityMask,
                "turning on 3D Terrain replaces the old relief style")
    assertEqual(terrain.supported(by: legacyCapabilities).visibilityMask & DeviceScreenMapProfile.poiVisibilityMask, 0,
                "the terrain default is accepted by a peer without POIs")
    assertEqual(terrain.supported(by: nearbyCapabilities), terrain,
                "POI-capable peers retain their visibility defaults")
    terrain.shows3DTerrain = false
    assertEqual(terrain.visibilityMask, otherLayers, "turning off 3D Terrain retains other map layers")
    assertEqual(
        try? DeviceScreenConfigurationCodec.decode(
            DeviceScreenConfigurationCodec.encode(
                nearbyDocument, capabilities: nearbyCapabilities
            ), capabilities: nearbyCapabilities
        ),
        nearbyDocument,
        "Nearby retains its own 16-byte map profile independently of picker selections"
    )
    assert(
        (try? DeviceScreenConfigurationCodec.encode(
            nearbyDocument, capabilities: legacyCapabilities
        )) == nil,
        "Nearby is rejected before the device advertises screen type 6"
    )
    for type in [ConfiguredDeviceScreenType.speed, .powerCadence, .clock, .music] {
        let gauge = DeviceScreenConfigurationDocument(
            defaultInstanceID: 42, instances: [.defaults(id: 42, type: type)]
        )
        assertEqual(
            try? DeviceScreenConfigurationCodec.decode(DeviceScreenConfigurationCodec.encode(gauge)),
            gauge, "gauge pages round trip as independent screens"
        )
        assert((try? DeviceScreenConfigurationCodec.encode(gauge, capabilities: legacyCapabilities)) == nil)
    }
    let radioDocument = DeviceScreenConfigurationDocument(
        defaultInstanceID: 6,
        instances: [.defaults(id: 6, type: .worldRadio)]
    )
    assertEqual(
        try? DeviceScreenConfigurationCodec.decode(DeviceScreenConfigurationCodec.encode(radioDocument)),
        radioDocument, "World Radio survives the configurable-screen wire round trip"
    )
    var productionCapabilities = DeviceScreenConfigurationCapabilities.v1
    productionCapabilities.supportedScreenTypes &= ~ConfiguredDeviceScreenType.worldRadio.bit
    assert(
        (try? DeviceScreenConfigurationCodec.encode(radioDocument, capabilities: productionCapabilities)) == nil,
        "production capabilities reject World Radio instances"
    )
    let elevationDocument = DeviceScreenConfigurationDocument(
        defaultInstanceID: 7,
        instances: [.defaults(id: 7, type: .elevation)]
    )
    assertEqual(
        try? DeviceScreenConfigurationCodec.decode(DeviceScreenConfigurationCodec.encode(elevationDocument)),
        elevationDocument, "Elevation survives the configurable-screen wire round trip"
    )
    assertEqual(elevationDocument.instances[0].name, "Elevation", "Elevation has a default screen name")
    productionCapabilities.supportedScreenTypes &= ~ConfiguredDeviceScreenType.elevation.bit
    assert(
        (try? DeviceScreenConfigurationCodec.encode(elevationDocument, capabilities: productionCapabilities)) == nil,
        "firmware without the Elevation screen rejects Elevation instances"
    )
    var navigation = DeviceScreenInstance.defaults(
        id: 1, type: .mapPlusNavigation, name: "Nav"
    )
    assertEqual(navigation.mapProfile?.rotationMode, 1, "navigation defaults to course up")
    navigation.mapProfile?.rotationMode = 0
    let northUp = DeviceScreenConfigurationDocument(
        defaultInstanceID: 1, instances: [navigation]
    )
    guard var northUpBytes = try? DeviceScreenConfigurationCodec.encode(northUp) else {
        assert(false, "north-up navigation must encode")
        return
    }
    assertEqual(try? DeviceScreenConfigurationCodec.decode(northUpBytes), northUp,
                "navigation orientation survives the wire round trip")
    // Strip the appended orientation, street-name and size bytes and repair
    // length/CRC to represent a pre-integration 18-byte navigation payload.
    northUpBytes.removeSubrange((northUpBytes.count - 7)..<(northUpBytes.count - 4))
    northUpBytes[17] = 18
    northUpBytes.removeLast(4)
    let legacyCRC = zipCRC32(northUpBytes)
    northUpBytes.append(contentsOf: (0..<4).map {
        UInt8(truncatingIfNeeded: legacyCRC >> ($0 * 8))
    })
    assertEqual(
        (try? DeviceScreenConfigurationCodec.decode(northUpBytes))?
            .instances.first?.mapProfile?.rotationMode,
        1, "legacy navigation payloads retain course up"
    )
    // The street-name setting is the Map + Navigation payload's 20th byte and
    // the turn panel size its 21st. Firmware without CAP2 extended bit 10
    // receives the 19-byte form, without bit 11 the 20-byte form.
    var quietNavigation = DeviceScreenInstance.defaults(
        id: 1, type: .mapPlusNavigation, name: "Nav"
    )
    assertEqual(quietNavigation.mapProfile?.streetNameShown, true,
                "Map + Navigation shows the street name by default")
    quietNavigation.mapProfile?.streetNameShown = false
    let quiet = DeviceScreenConfigurationDocument(
        defaultInstanceID: 1, instances: [quietNavigation]
    )
    guard let quietBytes = try? DeviceScreenConfigurationCodec.encode(quiet) else {
        assert(false, "a Map + Navigation screen without the street name must encode")
        return
    }
    assertEqual(quietBytes[17], 21, "the Map + Navigation profile carries the street-name and size bytes")
    assertEqual(quietBytes[quietBytes.count - 6], 0, "the street-name byte follows rotation")
    assertEqual(quietBytes[quietBytes.count - 5], 5, "the turn panel is size 5 by default")
    assertEqual(try? DeviceScreenConfigurationCodec.decode(quietBytes), quiet,
                "the street-name setting survives the wire round trip")
    var withoutStreetName = DeviceScreenConfigurationCapabilities.v1
    withoutStreetName.supportsMapNavigationStreetName = false
    guard let olderBytes = try? DeviceScreenConfigurationCodec.encode(
        quiet, capabilities: withoutStreetName
    ) else {
        assert(false, "firmware without the street-name setting still accepts Map + Navigation")
        return
    }
    assertEqual(olderBytes[17], 19, "firmware without the setting receives the 19-byte profile")
    assertEqual(
        (try? DeviceScreenConfigurationCodec.decode(olderBytes))?
            .instances.first?.mapProfile?.streetNameShown,
        true, "a 19-byte profile shows the street name"
    )
    var invalidStreetName = quietBytes
    invalidStreetName[invalidStreetName.count - 6] = 2
    invalidStreetName.removeLast(4)
    let invalidStreetNameCRC = zipCRC32(invalidStreetName)
    invalidStreetName.append(contentsOf: (0..<4).map {
        UInt8(truncatingIfNeeded: invalidStreetNameCRC >> ($0 * 8))
    })
    assert((try? DeviceScreenConfigurationCodec.decode(invalidStreetName)) == nil,
           "a street-name byte other than 0 or 1 is rejected")
    for size in DeviceScreenMapProfile.guidanceSizes {
        var sized = quietNavigation
        sized.mapProfile?.guidanceSize = size
        let sizedDocument = DeviceScreenConfigurationDocument(
            defaultInstanceID: 1, instances: [sized]
        )
        assert(sized.mapProfile?.isValid(for: .mapPlusNavigation) == true,
               "turn panel size \(size) is valid")
        guard let sizedBytes = try? DeviceScreenConfigurationCodec.encode(sizedDocument) else {
            assert(false, "turn panel size \(size) must encode")
            return
        }
        assertEqual(sizedBytes[sizedBytes.count - 5], size, "the size is the profile's last byte")
        assertEqual(try? DeviceScreenConfigurationCodec.decode(sizedBytes), sizedDocument,
                    "turn panel size \(size) survives the wire round trip")
    }
    var withoutGuidanceSize = DeviceScreenConfigurationCapabilities.v1
    withoutGuidanceSize.supportsMapNavigationGuidanceSize = false
    var smallPanel = quietNavigation
    smallPanel.mapProfile?.guidanceSize = 2
    guard let streetOnlyBytes = try? DeviceScreenConfigurationCodec.encode(
        DeviceScreenConfigurationDocument(defaultInstanceID: 1, instances: [smallPanel]),
        capabilities: withoutGuidanceSize
    ) else {
        assert(false, "firmware without the size setting still accepts Map + Navigation")
        return
    }
    assertEqual(streetOnlyBytes[17], 20, "firmware without the size receives the 20-byte profile")
    let streetOnlyProfile = (try? DeviceScreenConfigurationCodec.decode(streetOnlyBytes))?
        .instances.first?.mapProfile
    assertEqual(streetOnlyProfile?.streetNameShown, false,
                "a 20-byte profile keeps its street-name setting")
    assertEqual(streetOnlyProfile?.guidanceSize, 5, "a 20-byte profile gets the default turn panel")
    for invalidSize: UInt8 in [0, 7, 255] {
        var invalid = quietBytes
        invalid[invalid.count - 5] = invalidSize
        invalid.removeLast(4)
        let invalidCRC = zipCRC32(invalid)
        invalid.append(contentsOf: (0..<4).map {
            UInt8(truncatingIfNeeded: invalidCRC >> ($0 * 8))
        })
        assert((try? DeviceScreenConfigurationCodec.decode(invalid)) == nil,
               "a turn panel size of \(invalidSize) is rejected")
        var invalidProfile = quietNavigation.mapProfile
        invalidProfile?.guidanceSize = invalidSize
        assert(invalidProfile?.isValid(for: .mapPlusNavigation) == false,
               "the editor never keeps a turn panel size of \(invalidSize)")
    }
    var secondNavigation = navigation
    secondNavigation.id = 2
    secondNavigation.mapProfile?.rotationMode = 1
    let independent = DeviceScreenConfigurationDocument(
        defaultInstanceID: 1, instances: [navigation, secondNavigation]
    )
    assertEqual(
        try? DeviceScreenConfigurationCodec.decode(DeviceScreenConfigurationCodec.encode(independent)),
        independent, "duplicate navigation screens retain independent orientations"
    )
    navigation.mapProfile?.rotationMode = 2
    assert(navigation.mapProfile?.isValid(for: .mapPlusNavigation) == false,
           "navigation rejects unsupported orientation values")
    assertEqual(
        DeviceScreenConfigurationCodec.documentCRC(encoded),
        zipCRC32(Data(encoded.dropLast(4))),
        "screen configuration exposes the document CRC"
    )

    var corrupted = encoded
    corrupted[8] ^= 1
    assert(
        (try? DeviceScreenConfigurationCodec.decode(corrupted)) == nil,
        "screen configuration rejects a CRC mismatch"
    )

    var duplicate = document
    duplicate.instances[1].id = duplicate.instances[0].id
    assert(
        (try? duplicate.validate()) == nil,
        "screen configuration rejects duplicate stable IDs"
    )
    var emptyLayout = document
    emptyLayout.instances[1].rideStatsLayout = RideStatsLayout(
        slots: Array(repeating: .empty, count: RideStatsLayout.slotCount)
    )
    assert(
        (try? emptyLayout.validate()) == nil,
        "Ride Stats requires one visible widget"
    )

    var minimal = DeviceScreenConfigurationDocument(
        defaultInstanceID: 0x0102_0304,
        instances: [
            .defaults(
                id: 0x0102_0304,
                type: .navigation,
                name: "Nav"
            )
        ]
    )
    let minimalGolden = Data([
        0x53, 0x43, 0x56, 0x31, 0x01, 0x01, 0x04, 0x03, 0x02,
        0x01, 0x04, 0x03, 0x02, 0x01, 0x01, 0x01, 0x03, 0x01,
        0x00, 0x4e, 0x61, 0x76, 0x01, 0xd1, 0xb4, 0x07, 0x6f,
    ])
    assertEqual(
        try? DeviceScreenConfigurationCodec.encode(minimal),
        minimalGolden,
        "Swift screen codec matches the cross-language golden vector"
    )
    let originalID = minimal.instances[0].id
    assert(!minimal.setEnabled(false, instanceID: originalID),
           "the only enabled screen cannot be hidden")
    let addedID = try? minimal.add(
        type: .navigation,
        after: originalID,
        generator: DeviceScreenInstanceIDGenerator { 0x1234 }
    )
    assertEqual(addedID, 0x8000_1234, "new screen IDs use the stable generated namespace")
    assertEqual(minimal.instances[1].name, "Navigation 2", "duplicates get distinct default names")
}

@MainActor
func testDeviceScreenConfigurationController() {
    let suite = "DeviceScreenConfigurationTests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
        assert(false, "screen configuration test defaults should open")
        return
    }
    defer { defaults.removePersistentDomain(forName: suite) }

    do {
        var capabilities = DeviceScreenConfigurationCapabilities.v1
        capabilities.supportedScreenTypes &= ~ConfiguredDeviceScreenType.nearby.bit
        var productionDocument = DeviceScreenConfigurationDocument.legacyDefault
        for index in productionDocument.instances.indices {
            productionDocument.instances[index].mapProfile =
                productionDocument.instances[index].mapProfile?.supported(by: capabilities)
        }
        let terrainController = DeviceScreenConfigurationController(defaults: defaults)
        var snapshotRequest: Data?
        terrainController.connect(deviceID: "terrain-legacy", generation: 1,
            capabilities: capabilities, maximumPlaintextWriteBytes: 40,
            sendFrames: { frames, sent, _ in
                snapshotRequest = frames.first
                sent()
                return true
            })
        let snapshotID = readUInt32LE(snapshotRequest!, offset: 4)
        let snapshot = try! DeviceScreenConfigurationCodec.encode(
            productionDocument, capabilities: capabilities)
        for frame in screenConfigurationDownloadFrames(requestID: snapshotID,
                revision: 1, document: snapshot) {
            terrainController.receive(frame, deviceID: "terrain-legacy", generation: 1)
        }
        let catalog = DeviceScreenCatalog(terrainController.draft!, capabilities: capabilities,
                                          terrain: true, navigationTerrain: true)
        assert(!terrainController.hasUnsavedChanges, "viewing the catalog does not write settings")
        assertEqual(catalog.rows.prefix(5).map(\.id), productionDocument.instances.map(\.id),
                    "existing screen order is preserved")
        assertEqual(catalog.rows.dropFirst(5).map(\.type),
                    [.elevation, .speed, .powerCadence, .clock, .music, .map, .mapPlusNavigation],
                    "supported options include both terrain presets and exclude retired and unsupported types")
        assert(catalog.rows.dropFirst(5).allSatisfy { !$0.enabled }, "missing options are off")
        var terrain = catalog.rows[catalog.rows.count - 2]
        terrain.enabled = true
        terrainController.insert(terrain, in: catalog, deviceID: "terrain-legacy")
        assertEqual(terrainController.draft?.instances.last?.name, "3D Terrain",
                    "the terrain preset uses the rider-facing name")
        assertEqual(terrainController.draft?.instances.last?.mapProfile?.shows3DTerrain, true,
                    "the terrain preset enables the 3D renderer")
        assert(terrainController.canSave, "the 3D Terrain screen is a valid Map instance")
        let updated = DeviceScreenCatalog(terrainController.draft!, capabilities: capabilities,
                                         terrain: true, navigationTerrain: true)
        assertEqual(updated.rows.count, catalog.rows.count, "terrain is not duplicated on refresh")
        let onlyTerrain = DeviceScreenConfigurationDocument(defaultInstanceID: terrain.id, instances: [terrain])
        let withPlainMap = DeviceScreenCatalog(onlyTerrain, capabilities: capabilities,
                                               terrain: true, navigationTerrain: false)
        assert(withPlainMap.rows.contains { $0.type == .map && $0.mapProfile?.shows3DTerrain == false &&
            !$0.enabled }, "a terrain-only layout can restore the standard Map")
        var navigation = updated.rows.last!
        navigation.enabled = true
        terrainController.insert(navigation, in: updated, deviceID: "terrain-legacy")
        let terrainNavigation = terrainController.draft?.instances.last
        assertEqual(terrainNavigation?.name, "3D Terrain + Navigation", "navigation preset name")
        assertEqual(terrainNavigation?.type, .mapPlusNavigation, "navigation preset retains its screen type")
        assertEqual(terrainNavigation?.mapProfile?.shows3DTerrain, true, "navigation preset enables terrain")
        assertEqual(terrainNavigation?.mapProfile?.rotationMode, DeviceScreenMapProfile.mapPlusNavigationDefault.rotationMode, "navigation preset preserves default rotation")
        assertEqual(terrainNavigation?.mapProfile?.birdsEyeEnabled, true, "navigation preset starts in bird’s-eye view")
        for instance in terrainController.draft!.instances.suffix(2) {
            let profile = instance.mapProfile!
            assertEqual(profile.visibilityMask & (DeviceScreenMapProfile.roadVisibilityMask |
                DeviceScreenMapProfile.contoursVisibilityMask), 0, "new terrain screens start with relief only")
            assertEqual(profile.labelDensity, 0, "new terrain screens start without names")
        }
        assert(terrainController.canSave, "the 3D Terrain screen is a valid navigation instance")
        var edited = terrainNavigation!
        edited.mapProfile!.visibilityMask |= DeviceScreenMapProfile.roadVisibilityMask |
            DeviceScreenMapProfile.contoursVisibilityMask
        edited.mapProfile!.labelDensity = 2
        terrainController.update(instance: edited)
        let saved = try! DeviceScreenConfigurationCodec.decode(
            DeviceScreenConfigurationCodec.encode(terrainController.draft!, capabilities: capabilities),
            capabilities: capabilities)
        assertEqual(saved.instances.last, edited, "terrain layer settings survive the device wire format")
        assertEqual(saved.instances.dropLast().last?.mapProfile?.labelDensity, 0,
                    "changing navigation terrain leaves the separate terrain screen alone")
        terrainController.disconnect(deviceID: "terrain-legacy", generation: 1)
    }

    let source = ScreenConfigurationRequestIDSource()
    let controller = DeviceScreenConfigurationController(defaults: defaults)
    controller.setRequestIDGeneratorForTesting(
        DeviceScreenInstanceIDGenerator { source.next() }
    )
    var batches: [[Data]] = []
    controller.connect(
        deviceID: "device-a",
        generation: 10,
        capabilities: .v1,
        maximumPlaintextWriteBytes: 40,
        sendFrames: { frames, sent, _ in
            batches.append(frames)
            sent()
            return true
        }
    )
    assertEqual(controller.state, .loading, "controller requests a fresh device snapshot")
    guard let request = batches.first?.first else {
        assert(false, "controller should enqueue a snapshot request")
        return
    }
    let requestID = readUInt32LE(request, offset: 4)
    let document = DeviceScreenConfigurationDocument.legacyDefault
    let encoded = try! DeviceScreenConfigurationCodec.encode(document)
    for frame in screenConfigurationDownloadFrames(
        requestID: requestID,
        revision: 7,
        document: encoded
    ) {
        controller.receive(frame, deviceID: "wrong-device", generation: 10)
    }
    assertEqual(controller.state, .loading, "foreign device notifications are ignored")
    for frame in screenConfigurationDownloadFrames(
        requestID: requestID,
        revision: 7,
        document: encoded
    ) {
        controller.receive(frame, deviceID: "device-a", generation: 10)
    }
    assertEqual(controller.state, .ready, "a complete ordered snapshot becomes editable")
    assertEqual(controller.acknowledgedRevision, 7, "snapshot revision is retained")

    var edited = document.instances[0]
    edited.name = "Fast Map + Navigation"
    controller.update(instance: edited)
    assert(controller.canSave, "a valid changed draft can be saved")
    batches.removeAll()
    controller.save()
    assertEqual(controller.state, .saving, "save waits for a device acknowledgement")
    guard let upload = batches.first,
          let firstUpload = upload.first else {
        assert(false, "save should atomically enqueue upload chunks")
        return
    }
    let saveRequestID = readUInt32LE(firstUpload, offset: 4)
    let uploadedDocument = Data(upload.flatMap { $0.dropFirst(14) })
    controller.receive(
        screenConfigurationAcknowledgement(
            requestID: saveRequestID,
            result: .applied,
            revision: 8,
            documentCRC: DeviceScreenConfigurationCodec.documentCRC(
                uploadedDocument
            )!
        ),
        deviceID: "device-a",
        generation: 10
    )
    assertEqual(controller.state, .ready, "matching acknowledgement commits the draft")
    assertEqual(controller.acknowledgedRevision, 8, "acknowledgement advances the revision")
    assert(!controller.canSave, "an acknowledged draft is clean")

    edited.name = "Reconnect Draft"
    edited.mapProfile?.shows3DMapDetails = false
    controller.update(instance: edited)
    controller.disconnect(deviceID: "device-a", generation: 10)
    batches.removeAll()
    var previousFirmware = DeviceScreenConfigurationCapabilities.v1
    previousFirmware.supportsMap3DDetails = false
    controller.connect(
        deviceID: "device-a",
        generation: 11,
        capabilities: previousFirmware,
        maximumPlaintextWriteBytes: 40,
        sendFrames: { frames, sent, _ in
            batches.append(frames)
            sent()
            return true
        }
    )
    let reconnectRequestID = readUInt32LE(batches[0][0], offset: 4)
    for frame in screenConfigurationDownloadFrames(
        requestID: reconnectRequestID,
        revision: 8,
        document: uploadedDocument
    ) {
        controller.receive(frame, deviceID: "device-a", generation: 11)
    }
    assertEqual(
        controller.draft?.instances[0].name,
        "Reconnect Draft",
        "a transient reconnect preserves unsaved edits for the same device"
    )

    batches.removeAll()
    controller.save()
    assertEqual(controller.draft?.instances[0].mapProfile?.shows3DMapDetails, true,
                "older firmware can still save the remaining draft edits")
    let conflictUpload = batches[0]
    let conflictRequestID = readUInt32LE(conflictUpload[0], offset: 4)
    controller.receive(
        screenConfigurationAcknowledgement(
            requestID: conflictRequestID,
            result: .conflict,
            revision: 8,
            documentCRC: 0
        ),
        deviceID: "device-a",
        generation: 11
    )
    assertEqual(controller.state, .conflict, "stale revision enters explicit conflict state")
    guard let conflictRead = batches.last?.first,
          conflictRead.prefix(4) == Data(
            RideBLEGeneratedProtocolV1.screenConfigurationRequestMagic.utf8
          ) else {
        assert(false, "conflict should immediately request the current device version")
        return
    }
    var remoteDocument = document
    remoteDocument.instances[0].name = "Device Remote"
    let remoteEncoded = try! DeviceScreenConfigurationCodec.encode(remoteDocument)
    let conflictReadID = readUInt32LE(conflictRead, offset: 4)
    for frame in screenConfigurationDownloadFrames(
        requestID: conflictReadID,
        revision: 9,
        document: remoteEncoded
    ) {
        controller.receive(frame, deviceID: "device-a", generation: 11)
    }
    assertEqual(controller.state, .conflict, "fresh device data waits for the user's conflict choice")
    assertEqual(controller.acknowledgedRevision, 9, "conflict reload advances the save base revision")
    assertEqual(controller.draft?.instances[0].name, "Reconnect Draft",
                "conflict reload does not silently replace local edits")
    controller.keepDraftAfterConflict()
    assertEqual(controller.state, .ready, "the user can keep the local draft after reload")
    assert(controller.canSave, "kept conflict edits can be retried against the new revision")

    batches.removeAll()
    controller.save()
    let rejectedSaveID = readUInt32LE(batches[0][0], offset: 4)
    controller.receive(
        screenConfigurationAcknowledgement(
            requestID: rejectedSaveID,
            result: .applied,
            revision: 10,
            documentCRC: 0
        ),
        deviceID: "device-a",
        generation: 11
    )
    assert(
        controller.state == .failed("The device acknowledgement did not match this save."),
        "an applied acknowledgement with the wrong CRC is rejected"
    )
    assert(controller.hasUnsavedChanges,
           "a rejected acknowledgement preserves the user's draft")
    batches.removeAll()
    controller.retry()
    let retryRequestID = readUInt32LE(batches[0][0], offset: 4)
    for frame in screenConfigurationDownloadFrames(
        requestID: retryRequestID,
        revision: 10,
        document: remoteEncoded
    ) {
        controller.receive(frame, deviceID: "device-a", generation: 11)
    }
    assertEqual(controller.state, .ready,
                "retry refreshes the authoritative revision")
    assertEqual(controller.acknowledgedRevision, 10,
                "retry uses the new device revision")
    assertEqual(controller.draft?.instances[0].name, "Reconnect Draft",
                "refresh after a failed write preserves local edits")

    let timeoutController = DeviceScreenConfigurationController(
        defaults: defaults,
        requestTimeoutNanoseconds: 60_000_000_000
    )
    timeoutController.setRequestIDGeneratorForTesting(
        DeviceScreenInstanceIDGenerator { source.next() }
    )
    timeoutController.connect(
        deviceID: "device-timeout",
        generation: 1,
        capabilities: .v1,
        maximumPlaintextWriteBytes: 40,
        sendFrames: { _, sent, _ in
            sent()
            return true
        }
    )
    timeoutController.expirePendingRequestForTesting()
    assert(
        timeoutController.state == .failed(
            "Timed out waiting for screen settings from your Bicino."
        ),
        "a snapshot timeout becomes a recoverable failure"
    )

    var cacheBatches: [[Data]] = []
    let cachedA = DeviceScreenConfigurationController(
        defaults: defaults,
        requestTimeoutNanoseconds: 60_000_000_000
    )
    cachedA.connect(
        deviceID: "device-a",
        generation: 1,
        capabilities: .v1,
        maximumPlaintextWriteBytes: 40,
        sendFrames: { frames, sent, _ in
            cacheBatches.append(frames)
            sent()
            return true
        }
    )
    assertEqual(
        cachedA.draft?.instances[0].name,
        "Fast Map + Navigation",
        "an acknowledged configuration is cached per bike computer"
    )
    cachedA.disconnect(deviceID: "device-a", generation: 1)

    let uncachedB = DeviceScreenConfigurationController(
        defaults: defaults,
        requestTimeoutNanoseconds: 60_000_000_000
    )
    uncachedB.connect(
        deviceID: "device-b",
        generation: 1,
        capabilities: .v1,
        maximumPlaintextWriteBytes: 40,
        sendFrames: { _, sent, _ in
            sent()
            return true
        }
    )
    assert(uncachedB.draft == nil,
           "screen configuration cache entries never cross device identities")
    uncachedB.disconnect(deviceID: "device-b", generation: 1)

    cachedA.clearCache(deviceID: "device-a")
    let clearedA = DeviceScreenConfigurationController(
        defaults: defaults,
        requestTimeoutNanoseconds: 60_000_000_000
    )
    clearedA.connect(
        deviceID: "device-a",
        generation: 2,
        capabilities: .v1,
        maximumPlaintextWriteBytes: 40,
        sendFrames: { _, sent, _ in
            sent()
            return true
        }
    )
    assert(clearedA.draft == nil, "forgetting a device clears its screen cache")
    clearedA.disconnect(deviceID: "device-a", generation: 2)
}
