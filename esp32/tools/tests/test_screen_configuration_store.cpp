// Exercise the real persistence/legacy adapter with an in-memory NVS store.
#include "../../lib/ble_navigation/screen_configuration.cpp"
#include <cassert>

MapRenderSettings mapRenderSettings;

int main(int argc, char **argv) {
  using namespace screen_configuration;
  using namespace screen_configuration_protocol;
  {
    Document gauges{};
    gauges.instanceCount = 2;
    gauges.defaultInstanceID = 9;
    for (uint8_t i = 0; i < 2; ++i) {
      auto &face = gauges.instances[i];
      face.id = 9 + i;
      face.type = i == 0 ? ScreenType::Speed : ScreenType::PowerCadence;
      assert(setName(face, "Gauge", 5));
    }
    MapRenderSettings projected{};
    projectDocument(gauges, projected);
    assert(projected.defaultScreen == DEVICE_SCREEN_RIDE_STATS);
    assert(projected.enabledScreensMask == (1U << DEVICE_SCREEN_RIDE_STATS));
    projected.enabledScreensMask = 1U << DEVICE_SCREEN_MAP;
    importLegacy(gauges, projected, true, false);
    assert(gauges.instances[0].enabled && gauges.instances[1].enabled);
    assert(gauges.defaultInstanceID == 9);
    assert(gauges.instances[2].type == ScreenType::Map && gauges.instances[2].enabled);
    projectDocument(gauges, projected);
    assert(projected.defaultScreen == DEVICE_SCREEN_MAP);
  }
  assert(initialize(mapRenderSettings));
  Document document = activeSnapshot().document;
  const auto duplicateIndex = document.instanceCount;
  assert(document.instanceCount == (MUSIC_SCREEN_ENABLED ? 7 : 6));
  assert(document.defaultInstanceID == 4);
  assert(document.instances[5].type == ScreenType::Clock);
  if (MUSIC_SCREEN_ENABLED)
    assert(document.instances[6].type == ScreenType::Music);
  for (uint8_t i = 0; i < document.instanceCount; ++i) {
    const auto &screen = document.instances[i];
    assert(screen.enabled && screen.id == static_cast<uint32_t>(screen.type) + 1);
    assert(screen.type != ScreenType::Speed && screen.type != ScreenType::PowerCadence &&
           screen.type != ScreenType::Elevation);
  }
  document.instances[0].mapProfile.visibilityMask &= ~(1UL << 8);
  document.instances[0].mapProfile.visibilityMask |=
      map_profile_protocol::VISIBILITY_CONTOURS;
  document.instances[2].mapProfile.visibilityMask |=
      map_profile_protocol::VISIBILITY_CONTOURS;
  auto duplicate = document.instances[2];
  duplicate.id = 0x80000001;
  duplicate.mapProfile.zoomLevel = 5;
  document.instances[document.instanceCount++] = duplicate;
  document.defaultInstanceID = duplicate.id;
  auto disabled = duplicate;
  disabled.id += 1;
  disabled.enabled = false;
  document.instances[document.instanceCount++] = disabled;
  std::array<uint8_t, MAX_DOCUMENT_BYTES> bytes{};
  auto length = encodeDocument(document, bytes.data(), bytes.size());
  assert(commit(1, activeSnapshot().revision, bytes.data(), length).published);
  MapRenderSettings projected = mapRenderSettings;
  projectDocument(activeSnapshot().document, projected);
  assert((projected.mapStyle.visibilityMask &
          map_profile_protocol::VISIBILITY_CONTOURS) != 0);
  assert((projected.mapNavigationStyle.visibilityMask &
          map_profile_protocol::VISIBILITY_CONTOURS) != 0);

  if (argc > 1 && std::strcmp(argv[1], "downgrade") == 0) {
    const auto revision = activeSnapshot().revision;
    // Patch the persisted Map payload, maintaining both document and slot CRCs.
    for (auto &item : preferences_test::stores[kNamespace]) {
      if (item.first != "slotA" && item.first != "slotB") continue;
      auto &slot = item.second;
      const auto length = readUInt16LE(slot.data() + 12);
      auto *documentBytes = slot.data() + kSlotHeaderBytes;
      size_t offset = DOCUMENT_HEADER_BYTES;
      for (uint8_t i = 0; i < documentBytes[5]; ++i) {
        const auto type = static_cast<ScreenType>(documentBytes[offset + 4]);
        const auto payload = readUInt16LE(documentBytes + offset + 7);
        const auto start = offset + 9 + documentBytes[offset + 6];
        if (type == ScreenType::Map) {
          auto *mask = documentBytes + start + 7;
          writeUInt32LE(mask, readUInt32LE(mask) | (1u << 17));
        }
        offset = start + payload;
      }
      writeUInt32LE(documentBytes + length - 4, crc32(documentBytes, length - 4));
      writeUInt32LE(slot.data() + slot.size() - 4, crc32(slot.data(), slot.size() - 4));
    }
    ready = false;
    assert(initialize(mapRenderSettings));
    assert(activeSnapshot().revision == revision);
    assert(activeSnapshot().document.instanceCount == document.instanceCount);
    assert(activeSnapshot().document.defaultInstanceID == duplicate.id);
    assert(activeSnapshot().document.instances[duplicateIndex].mapProfile.zoomLevel == 5);
    assert(!activeSnapshot().document.instances[duplicateIndex + 1].enabled);
    assert((activeSnapshot().document.instances[duplicateIndex].mapProfile.visibilityMask & (1u << 17)) == 0);
    ready = false;
    assert(initialize(mapRenderSettings)); // migration is durable, not repeated
    assert(activeSnapshot().revision == revision);
    return 0;
  }

  if (argc > 1 && std::strcmp(argv[1], "nearby") == 0) {
    // POI-enabled firmware persisted the default duplicate as a Nearby screen.
    // Without the Nearby runtime, boot keeps every other screen instead of
    // replacing the document with migrated defaults.
    const auto revision = activeSnapshot().revision;
    for (auto &item : preferences_test::stores[kNamespace]) {
      if (item.first != "slotA" && item.first != "slotB") continue;
      auto &slot = item.second;
      const auto length = readUInt16LE(slot.data() + 12);
      auto *documentBytes = slot.data() + kSlotHeaderBytes;
      size_t offset = DOCUMENT_HEADER_BYTES;
      for (uint8_t i = 0; i < documentBytes[5]; ++i) {
        if (readUInt32LE(documentBytes + offset) == duplicate.id)
          documentBytes[offset + 4] = static_cast<uint8_t>(ScreenType::Nearby);
        offset += 9 + documentBytes[offset + 6] +
                  readUInt16LE(documentBytes + offset + 7);
      }
      writeUInt32LE(documentBytes + length - 4, crc32(documentBytes, length - 4));
      writeUInt32LE(slot.data() + slot.size() - 4, crc32(slot.data(), slot.size() - 4));
    }
    uint32_t firstEnabled = 0;
    for (uint8_t i = 0; i < document.instanceCount && firstEnabled == 0; ++i)
      if (document.instances[i].enabled && document.instances[i].id != duplicate.id)
        firstEnabled = document.instances[i].id;
    for (int boot = 0; boot < 2; ++boot) { // the migration is durable
      ready = false;
      assert(initialize(mapRenderSettings));
      const Document &restored = activeSnapshot().document;
      if (map_profile_protocol::POIS_RUNTIME_ENABLED) {
        // The Nearby runtime keeps the screen. Only the patched type is
        // checked: its slot still carries the Map default's legacy digest.
        assert(restored.instanceCount == document.instanceCount);
        assert(restored.instances[duplicateIndex].id == duplicate.id &&
               restored.instances[duplicateIndex].type == ScreenType::Nearby);
        continue;
      }
      assert(activeSnapshot().revision == revision);
      assert(restored.instanceCount == document.instanceCount - 1);
      for (uint8_t i = 0, kept = 0; i < document.instanceCount; ++i) {
        const ScreenInstance &expected = document.instances[i];
        if (expected.id == duplicate.id) continue;
        const ScreenInstance &actual = restored.instances[kept++];
        assert(actual.id == expected.id && actual.type == expected.type);
        assert(actual.enabled == expected.enabled);
        assert(actual.nameLength == expected.nameLength &&
               std::memcmp(actual.name.data(), expected.name.data(),
                           expected.nameLength) == 0);
        assert(actual.mapProfile.zoomLevel == expected.mapProfile.zoomLevel);
      }
      assert(restored.defaultInstanceID == firstEnabled);
      assert(!restored.instances[restored.instanceCount - 1].enabled);
    }
    return 0;
  }

  // This is the render-time projection installed while viewing duplicate Map.
  mapRenderSettings.mapStyle.zoomLevel = 5;
  if (argc > 1 && std::strcmp(argv[1], "legacy") == 0) {
    // A legacy app changes only rotation; stored primary zoom remains 3.
    Preferences legacy;
    assert(legacy.begin("mapSettings", false));
    assert(legacy.putUChar("mapRotMode", 1) == 1);
    legacy.end();
    mapRenderSettings.mapRotationMode = 1;
    noteLegacySettingsChanged(100, 6);
    resetTransferState(); // Reconnect cannot cancel already persisted changes.
    assert(processLegacySettings(mapRenderSettings, 400));
    assert(activeSnapshot().document.instances[2].mapProfile.zoomLevel == 3);
    assert(activeSnapshot().document.instances[2].mapProfile.rotationMode == 1);
    assert(activeSnapshot().document.instances[duplicateIndex].mapProfile.zoomLevel == 5);
    assert(!activeSnapshot().document.instances[duplicateIndex + 1].enabled);
    assert(activeSnapshot().document.defaultInstanceID == duplicate.id);
    assert((activeSnapshot().document.instances[0].mapProfile.visibilityMask &
            (1UL << 8)) == 0);
    noteLegacySettingsChanged(500, 13);
    assert(processLegacySettings(mapRenderSettings, 800));
    assert(activeSnapshot().document.instances[duplicateIndex + 1].enabled);
    assert(activeSnapshot().document.defaultInstanceID == duplicate.id);
  } else {
    // A rename must not replace the visible duplicate's render-time settings.
    assert(setName(document.instances[0], "Renamed", 7));
    length = encodeDocument(document, bytes.data(), bytes.size());
    assert(commit(2, activeSnapshot().revision, bytes.data(), length).published);
    assert(mapRenderSettings.mapStyle.zoomLevel == 5);
    Preferences legacy;
    assert(legacy.begin("mapSettings", true));
    assert(legacy.getUChar("zoomLevel", 0) == 3);
    legacy.end();
    // A failed save must likewise preserve the currently rendered profile.
    preferences_test::failPutKey = "slotB";
    assert(commit(3, activeSnapshot().revision, bytes.data(), length).result ==
           CommitResult::PersistenceFailed);
    assert(mapRenderSettings.mapStyle.zoomLevel == 5);

    // An owner who hides Clock and removes Music keeps that choice on reboot.
    preferences_test::failPutKey.clear();
    document = makeMigratedDocument(MapRenderSettings{});
    document.instances[5].enabled = false;
    document.instanceCount = 6;
    length = encodeDocument(document, bytes.data(), bytes.size());
    assert(commit(4, activeSnapshot().revision, bytes.data(), length).published);
    ready = false;
    assert(initialize(mapRenderSettings));
    const auto restored = activeSnapshot().document;
    assert(restored.instanceCount == 6 && !restored.instances[5].enabled);

    // Independent per-screen opt-outs survive a reboot and a v43 app edit.
    document = restored;
    document.instances[document.instanceCount++] = duplicate;
    const auto originalLength = encodeDocument(document, bytes.data(), bytes.size());
    assert(document.instances[0].mapProfile.shows3DMapDetails());
    assert(document.instances[2].mapProfile.shows3DMapDetails());
    document.instances[0].mapProfile.visibilityMask |= DISABLE_3D_MAP_DETAILS;
    document.instances[6].mapProfile.visibilityMask |= DISABLE_3D_MAP_DETAILS;
    length = encodeDocument(document, bytes.data(), bytes.size());
    assert(length != 0 && length == originalLength);
    assert(commit(5, activeSnapshot().revision, bytes.data(), length, {}, false).result ==
           CommitResult::Unsupported);
    assert(commit(6, activeSnapshot().revision, bytes.data(), length).published);
    ready = false;
    assert(readLegacyProjection(mapRenderSettings));
    assert(initialize(mapRenderSettings));
    const auto &saved = activeSnapshot().document;
    projectDocument(saved, projected);
    assert(!projected.mapNavigationStyle.show3DDetails && projected.mapStyle.show3DDetails);
    assert(!saved.instances[6].mapProfile.shows3DMapDetails());
    assert(!isValidMapProfile(saved.instances[6].mapProfile, ScreenType::Nearby));
    length = encodeDocument(saved, bytes.data(), bytes.size(), false);
    Document older{};
    assert(decodeDocument(bytes.data(), length, older) == DecodeResult::Complete);
    assert(older.instances[0].mapProfile.shows3DMapDetails());
    assert(older.instances[6].mapProfile.shows3DMapDetails());
    std::swap(older.instances[2], older.instances[6]);
    older.instances[2].mapProfile.zoomLevel = 4;
    length = encodeDocument(older, bytes.data(), bytes.size());
    const auto revision = activeSnapshot().revision;
    const auto ack = commit(7, revision, bytes.data(), length, {}, false);
    assert(ack.published && ack.documentCRC == documentCRC(bytes.data(), length));
    assert(commit(7, revision, bytes.data(), length, {}, false).revision == ack.revision);
    ready = false;
    assert(readLegacyProjection(mapRenderSettings));
    assert(initialize(mapRenderSettings));
    const auto &edited = activeSnapshot().document;
    assert(!edited.instances[0].mapProfile.shows3DMapDetails());
    assert(!edited.instances[2].mapProfile.shows3DMapDetails());
    assert(edited.instances[2].mapProfile.zoomLevel == 4);
    assert(edited.instances[6].mapProfile.shows3DMapDetails());
    assert(activeSnapshot().revision == ack.revision);
    const auto before = contentChangeCount();
    assert(commit(8, ack.revision, bytes.data(), length, {}, false).published);
    assert(contentChangeCount() == before);
  }
}
