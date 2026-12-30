"""Maps live only on removable SD, and the boot's storage backend stays pinned.

These tests compile the production Storage, the BLE map-download entry and
active-map status read, the map-renderer entry points and the map transfer
server's root binding into host harnesses whose filesystem, card and FFat are
fakes that count every call (the operation journal is real). Each harness also
runs against small mutations of the production text, so a reintroduced FFat
map read or live backend switch fails the test instead of merely changing
source shape.
"""

from pathlib import Path
import struct
import subprocess
import tempfile
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "tools/tests"


def source(path):
    return (ROOT / path).read_text(encoding="utf-8")


def between(text, start, end):
    first = text.index(start)
    return text[first:text.index(end, first)]


def run_harness(text, name, extra_args=(), flags=(), sources=()):
    with tempfile.TemporaryDirectory() as directory:
        unit = Path(directory) / f"{name}.cpp"
        binary = Path(directory) / name
        unit.write_text(text, encoding="utf-8")
        subprocess.run(
            ["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", *flags,
             "-I", str(TESTS), "-I", str(ROOT / "lib/ble_navigation"), str(unit),
             *(str(ROOT / extra) for extra in sources), "-o", str(binary)],
            check=True)
        return subprocess.run([str(binary), *extra_args], capture_output=True,
                              text=True)


def mutated(text, old, new):
    if old not in text:
        raise AssertionError("mutation anchor missing: " + old)
    return text.replace(old, new, 1)


def matching_brace(text, opening):
    depth = 0
    index = opening
    while index < len(text):
        if text.startswith("//", index):
            index = text.index("\n", index)
        elif text.startswith("/*", index):
            index = text.index("*/", index) + 1
        elif text[index] in "\"'":
            quote = text[index]
            index += 1
            while text[index] != quote:
                index += 2 if text[index] == "\\" else 1
        elif text[index] == "{":
            depth += 1
        elif text[index] == "}":
            depth -= 1
            if depth == 0:
                return index
        index += 1
    raise AssertionError("unterminated definition")


def definition(text, signature):
    """Returns one production function, including a function-try handler."""
    start = text.index(signature)
    end = matching_brace(text, text.index("{", start))
    handler = len(text) - len(text[end + 1:].lstrip())
    if text.startswith("catch", handler):
        end = matching_brace(text, text.index("{", handler))
    return text[start:end + 1] + "\n"


RENDERER_ENTRY_POINTS = (
    "bool mapFilesAvailable()",
    "bool findMapBlock(",
    "bool isTerrainTileFolder(",
    "std::optional<bool> probeTerrainGrid(",
    "Maps::MapBlock *Maps::readMapBlock(String fileName)",
    "map_probe_diagnostics::Result\nMaps::activateVectorMapFolderOnStorageOwner(",
    "map_probe_diagnostics::Result\nMaps::probeVectorMapFolderOnStorageOwner(",
    "void Maps::dropCachedBlocks()",
    "bool Maps::switchVectorMapFolderOnStorageOwner(",
    "bool Maps::requestStorageControl(",
    "bool Maps::requestVectorMapFolderActivation(",
    "bool Maps::processPendingNearbySearch()",
    "void Maps::bindMapStorageRoot(",
)


def renderer_harness(mutate=None):
    maps = source("lib/maps/src/maps.cpp")
    renderer = between(maps, "struct Maps::MapReadBuffer {",
                       "bool Maps::refreshBuildingPages(")
    renderer += "".join(definition(maps, signature)
                        for signature in RENDERER_ENTRY_POINTS)
    if mutate is not None:
        renderer = mutate(renderer)
    harness = source("tools/tests/map_storage_boundary_harness.cpp")
    return harness.replace("// PRODUCTION_RENDERER", renderer)


def run_renderer(text, name):
    with tempfile.TemporaryDirectory() as root:
        installed = Path(root) / "maps/a"
        (installed / "+000+000").mkdir(parents=True)
        (installed / "assets").mkdir()
        (installed / "+000+000/0_0.fmb").write_bytes(b"FMB-test-block")
        terrain = struct.pack("<hBB", 400, 180, 0) * (33 * 33)
        shade = bytes([180]) * (129 * 129)
        (installed / "+000+000/0_0.fme").write_bytes(
            struct.pack("<4siiI", b"FME1", 0, 0, zlib.crc32(terrain)) + terrain)
        (installed / "+000+000/0_0.fmh").write_bytes(
            struct.pack("<4siiI", b"FMH1", 0, 0, zlib.crc32(shade)) + shade)
        (installed / "assets/street-labels.fma").write_bytes(b"font")
        # readMapBlock's legacy ASCII parser keeps two unused locals, and glibc
        # marks closedir nonnull, an attribute GCC drops from findMapBlock's
        # deleter type with a warning.
        return run_harness(text, name, (root,),
                           ("-Wno-unused-variable",
                            "-Wno-unused-but-set-variable",
                            "-Wno-ignored-attributes"))


def map_entry():
    """The BLE active-map status read and map-download entry, as compiled."""
    ble = source("lib/ble_navigation/ble_navigation.cpp")
    start = ble.index("struct ActivePresentationCache {")
    reader = ble.index("readActiveMapStatusSnapshot() {", start)
    status = ble[start:matching_brace(ble, ble.index("{", reader)) + 1] + "\n"
    entry = (definition(ble, "static map_status_work::Result probeMapEntry()") +
             definition(ble, "static void finishMapEntry("))
    return status, entry


def storage_harness(mutate=None, mutate_entry=None):
    header = "\n".join(
        line for line in source("lib/storage/storage.hpp").splitlines()
        if not line.startswith(("#include", "#pragma")))
    header = header.replace("private:", "public:")
    cpp = source("lib/storage/storage.cpp")
    unavailable_root = next(
        line.strip() for line in cpp.splitlines() if "kUnavailableMapRoot =" in line)
    methods = "\n".join([
        between(cpp, "Storage::Storage()", "bool Storage::pollShutdownQuiescence()"),
        between(cpp, "void Storage::pinBackendForBoot()",
                "const char *Storage::storageBackendName() const"),
        between(cpp, "StoragePreparation Storage::prepareDiagnosticsStorage()",
                "uint64_t Storage::diagnosticsSdFreeBytes() const"),
        between(cpp, "esp_err_t Storage::initSD()",
                "esp_err_t Storage::mountRemovableStorage()"),
        between(cpp, "esp_err_t Storage::initSPIFFS()",
                "SDCardInfo Storage::getSDCardInfo()"),
        between(cpp, "bool Storage::getSdLoaded() const", "\n/**"),
    ])
    if mutate is not None:
        methods = mutate(methods)
    status, entry = map_entry()
    if mutate_entry is not None:
        status, entry = mutate_entry(status, entry)
    harness = source("tools/tests/storage_backend_pin_harness.cpp")
    harness = harness.replace("// PRODUCTION_HEADER", header)
    harness = harness.replace("// PRODUCTION_UNAVAILABLE_ROOT", unavailable_root)
    harness = harness.replace("// PRODUCTION_METHODS", methods)
    # The status reader keeps its snapshot and cache in .bss through the
    # firmware's StartupConstructed template; the sliced source needs it too.
    startup_constructed = "\n".join(
        line for line in source("lib/utils/src/startup_constructed.hpp").splitlines()
        if not line.startswith("#pragma"))
    harness = harness.replace("// PRODUCTION_ACTIVE_MAP_STATUS", startup_constructed + "\n" + status)
    return harness.replace("// PRODUCTION_ENABLE_MAP", entry)


SERVER_METHODS = (
    "void MapTransferHttpServer::bindStorageRoot(",
    "std::string MapTransferHttpServer::selectionOperationID(",
    "void MapTransferHttpServer::observeBootSelection(",
)


def binding_harness(mutate=None):
    server = source("lib/map_transfer_http/map_transfer_http.cpp")
    methods = "".join(definition(server, signature)
                      for signature in SERVER_METHODS)
    if mutate is not None:
        methods = mutate(methods)
    harness = source("tools/tests/map_transfer_root_binding_harness.cpp")
    return harness.replace("// PRODUCTION_SERVER", methods)


def run_binding(text, name):
    with tempfile.TemporaryDirectory() as card:
        return run_harness(text, name, (card,), sources=(
            "lib/map_transfer/map_operation_journal.cpp",
            "lib/device_transfer/durable_operation.cpp"))


class BootPinnedStorageTests(unittest.TestCase):
    def test_backend_is_pinned_and_maps_never_resolve_to_ffat(self):
        result = run_harness(storage_harness(), "storage_pin")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_ffat_never_formats_bytes_of_unknown_provenance(self):
        mutations = {
            "format without a durable ownership record": lambda methods: mutated(
                methods,
                "    if (internal_storage::recordGeometry(assessment))\n"
                '      mounted = FFat.begin(true, "/sdcard", 20, "ffat");',
                "    (void)internal_storage::recordGeometry(assessment);\n"
                '    mounted = FFat.begin(true, "/sdcard", 20, "ffat");'),
            "format before recording ownership": lambda methods: mutated(
                methods,
                "    if (internal_storage::recordGeometry(assessment))\n"
                '      mounted = FFat.begin(true, "/sdcard", 20, "ffat");',
                '    mounted = FFat.begin(true, "/sdcard", 20, "ffat") &&\n'
                "              internal_storage::recordGeometry(assessment);"),
            "mount without wear-levelling evidence": lambda methods: mutated(
                methods,
                "assessment.erased, assessment.record, assessment.wearLevellingValid",
                "assessment.erased, assessment.record, true"),
            "relocated volume mounted": lambda methods: mutated(
                methods, "plan == InternalMountPlan::MountExisting",
                "plan != InternalMountPlan::FormatErased"),
            "owned volume not reformatted": lambda methods: mutated(
                methods, ' || FFat.begin(true, "/sdcard", 20, "ffat");', ";"),
            "adopted volume never recorded": lambda methods: mutated(
                methods,
                "    if (mounted)\n      (void)internal_storage::recordGeometry(assessment);\n",
                ""),
        }
        for name, mutate in mutations.items():
            with self.subTest(name):
                result = run_harness(storage_harness(mutate), "storage_ffat_mutant")
                self.assertEqual(result.returncode, 42, result.stderr)

    def test_ffat_decision_line_reports_every_format(self):
        # The partition-layout gates read STORAGE_FFAT from serial: AMOLED
        # profiles compile out ESP_LOGI, and a reformat after a failed mount
        # must not read as a plain mount.
        mutations = {
            "decision logged with ESP_LOGI": lambda methods: mutated(
                methods, 'Serial.printf("STORAGE_FFAT',
                'ESP_LOGI(TAG, "STORAGE_FFAT'),
            "first format not reported": lambda methods: mutated(
                methods, "    formatted = mounted;\n", "    formatted = false;\n"),
            "reformat reported as a plain mount": lambda methods: mutated(
                methods, "formatted = mounted && !plainMount;",
                "formatted = false;"),
        }
        for name, mutate in mutations.items():
            with self.subTest(name):
                result = run_harness(storage_harness(mutate), "storage_ffat_log_mutant")
                self.assertEqual(result.returncode, 42, result.stderr)

    def test_live_backend_switch_or_ffat_map_root_is_detected(self):
        mutations = {
            "explicit initSD after pin mounts again": lambda methods: mutated(
                methods,
                "  if (!storage_mount_policy::mayChangeMount(backendPinned()))\n"
                "    return ESP_ERR_INVALID_STATE;\n"
                "  return mountRemovableStorage();",
                "  return mountRemovableStorage();"),
            "map-download validation remounts a card": lambda methods: mutated(
                methods, "  if (!ready)\n    isSdLoaded = false;",
                "  if (!ready && mountRemovableStorage() != ESP_OK)\n"
                "    isSdLoaded = false;"),
            "FFat fallback re-mounted at runtime": lambda methods: mutated(
                methods,
                "esp_err_t Storage::initSPIFFS() {\n"
                "  if (!storage_mount_policy::mayChangeMount(backendPinned()))\n"
                "    return ESP_ERR_INVALID_STATE;",
                "esp_err_t Storage::initSPIFFS() {"),
            "map root names FFat's mount": lambda methods: mutated(
                methods, 'return mapStorageAvailable() ? "/sdcard" : kUnavailableMapRoot;',
                'return "/sdcard";'),
            "FFat counted as map storage": lambda methods: mutated(
                methods,
                "removableHoldsMaps(isSdLoaded.load(),\n"
                "                                               internalFallbackMounted.load())",
                "removableHoldsMaps(true, false)"),
        }
        for name, mutate in mutations.items():
            with self.subTest(name):
                result = run_harness(storage_harness(mutate), "storage_pin_mutant")
                self.assertEqual(result.returncode, 42, result.stderr)

    def test_map_requests_without_a_usable_card_are_detected(self):
        mutations = {
            "status reads the active pointer without map storage": (
                lambda status, entry: (mutated(
                    status, "  if (!storage.mapStorageAvailable()) {\n"
                    "    // Without a card", "  if (false) {\n    // Without a card"),
                    entry)),
            "download entry ignores the card check": (
                lambda status, entry: (status, mutated(
                    entry, "const bool mounted = storage.ensureSdMounted();",
                    "const bool mounted = storage.ensureSdMounted() || true;"))),
        }
        for name, mutate in mutations.items():
            with self.subTest(name):
                result = run_harness(storage_harness(mutate_entry=mutate),
                                     "storage_entry_mutant")
                self.assertEqual(result.returncode, 42, result.stderr)

    def test_an_explicit_download_retry_cannot_bypass_the_pin(self):
        # Even an entry that asks Storage to mount again keeps the boot's
        # backend: the refusal is central, not in the caller.
        retry = lambda status, entry: (status, mutated(
            entry, "const bool mounted = storage.ensureSdMounted();",
            "const bool mounted = (storage.initSD() == ESP_OK ||\n"
            "                            storage.initSPIFFS() == ESP_OK ||\n"
            "                            true) && storage.ensureSdMounted();"))
        result = run_harness(storage_harness(mutate_entry=retry), "storage_retry")
        self.assertEqual(result.returncode, 0, result.stderr)


class MapTransferRootBindingTests(unittest.TestCase):
    def test_boot_recovery_reads_the_operation_journal_on_the_bound_card(self):
        result = run_binding(binding_harness(), "root_binding")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_unbound_server_roots_are_detected(self):
        mutations = {
            "binding keeps the empty root": (
                "  storageRoot_ = std::move(storageRoot);\n", "  (void)storageRoot;\n"),
            "installer keeps the unbound root": (
                "  installer_ = MapTransferInstaller(storageRoot_);\n", ""),
        }
        for name, (old, new) in mutations.items():
            with self.subTest(name):
                result = run_binding(
                    binding_harness(lambda text, o=old, n=new: mutated(text, o, n)),
                    "root_binding_mutant")
                self.assertEqual(result.returncode, 42, result.stderr)


class SdOnlyRendererStorageTests(unittest.TestCase):
    def test_renderer_reads_maps_only_from_removable_storage(self):
        result = run_renderer(renderer_harness(), "map_storage")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_an_activation_that_keeps_the_shown_map_loaded_is_detected(self):
        # Reading the new map beside a dense city's blocks ran out of memory.
        for release in ("  dropCachedBlocks();\n  labelFontAsset",
                        "  labelFontAsset.releaseBitmaps();\n  try"):
            kept = release.replace("dropCachedBlocks();", "").replace(
                "labelFontAsset.releaseBitmaps();", "")
            with self.subTest(release):
                result = run_renderer(
                    renderer_harness(lambda text, o=release, n=kept: mutated(text, o, n)),
                    "map_storage_retained")
                self.assertEqual(result.returncode, 42, result.stderr)

    def test_terrain_capability_is_scoped_to_successful_storage_selection(self):
        with tempfile.TemporaryDirectory() as root:
            base = Path(root)
            legacy = base / "VECTMAP"
            for group in range(16):
                folder = legacy / f"{group:+04d}+000"
                folder.mkdir(parents=True)
                for tile in range(256):
                    (folder / f"{tile // 16}_{tile % 16}.fmb").touch()
            (legacy / "+000+000/._0_0.fme").touch()
            nested = legacy / "other-map/+000+000"
            nested.mkdir(parents=True)
            (nested / "0_0.fme").touch()
            (base / "flat").mkdir()
            (base / "flat/.verified.sha256").write_text("a" * 64)
            (base / "terrain/+000+000").mkdir(parents=True)
            (base / "terrain/+000+000/0_0.fme").touch()
            (base / "terrain/.verified.sha256").write_text("b" * 64)
            result = run_harness(renderer_harness(), "terrain_selection", (root, "terrain"),
                                 ("-Wno-unused-variable", "-Wno-unused-but-set-variable",
                                  "-Wno-ignored-attributes"))
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_reintroduced_map_io_without_removable_storage_is_detected(self):
        gate = "if (!mapFilesAvailable())"
        mutations = {
            "map storage treated as always present": (
                "bool mapFilesAvailable() { return storage.mapStorageAvailable(); }",
                "bool mapFilesAvailable() { return true; }"),
            "missing-block lookup opens files": (
                "MapBlock *mblock = blockOwner.get();\n  " + gate,
                "MapBlock *mblock = blockOwner.get();\n  if (false)"),
            "directory probe walks the tree": (
                "if (!mapFilesAvailable() || depth > 6",
                "if (depth > 6"),
            "root probe stats the volume": (
                "map_probe_diagnostics::Result result;\n  " + gate,
                "map_probe_diagnostics::Result result;\n  if (false)"),
            "root switch loads fonts and indexes": (
                "[[maybe_unused]] uint8_t probedBlockVersion) {\n  " + gate,
                "[[maybe_unused]] uint8_t probedBlockVersion) {\n  if (false)"),
            "queued storage work is admitted": (
                "  if (!mapFilesAvailable()) return false;\n"
                "  if (work == nullptr",
                "  if (work == nullptr"),
            "activation is admitted": (
                "  if (!mapFilesAvailable()) return false; // Activation",
                "  // Activation"),
            "Nearby opens the POI index": (
                "if (!mapFilesAvailable() || nearbyCoverageBlocks.empty())",
                "if (nearbyCoverageBlocks.empty())"),
        }
        for name, (old, new) in mutations.items():
            with self.subTest(name):
                result = run_renderer(
                    renderer_harness(lambda text, o=old, n=new: mutated(text, o, n)),
                    "map_storage_mutant")
                self.assertEqual(result.returncode, 42, result.stderr)


class SdOnlyMapCallerContractTests(unittest.TestCase):
    """Source contracts for the callers the harnesses cannot compile."""

    def test_terrain_frame_does_not_discover_pack_files(self):
        frame = definition(source("lib/maps/src/maps.cpp"), "bool Maps::readVectorMap(\n")
        for entry in ("findMapBlock(", "probeTerrainGrid(", "::opendir(", "::readdir("):
            self.assertNotIn(entry, frame)

    def test_map_code_takes_its_root_from_storage(self):
        files = [path for path in (ROOT / "lib/maps/src").iterdir()
                 if path.suffix in (".cpp", ".hpp", ".h") and path.name != "mapVars.h"]
        files += sorted((ROOT / "lib/map_transfer").glob("*.[ch]pp"))
        files += sorted((ROOT / "lib/map_transfer_http").glob("*.[ch]pp"))
        files += [ROOT / "lib/ble_navigation/ble_navigation.cpp",
                  ROOT / "src/main.cpp"]
        for path in files:
            with self.subTest(path.name):
                self.assertNotIn('"/sdcard', path.read_text(encoding="utf-8"))
        # mapVars.h keeps only a commented-out legacy raster path.
        maps = source("lib/maps/src/maps.cpp")
        self.assertNotIn("mapRenderFolder", maps.replace("//   sprintf(tileFile, mapRenderFolder", ""))

    def test_setup_pins_storage_before_any_owner_and_skips_maps_without_sd(self):
        main = source("src/main.cpp")
        setup = main[main.index("void setup()"):main.index("void loop()")]
        pin = setup.index("storage.pinBackendForBoot();")
        self.assertLess(setup.index("storage.initSPIFFS();"), pin)
        self.assertLess(pin, setup.index("mapView.bindMapStorageRoot(storage.mapStorageRoot());"))
        # Earlier references are shutdown callbacks; the first use after the pin
        # binds the transfer server before boot recovery reads its journal.
        bind = setup.index("mapTransferHttp.bindStorageRoot(storage.mapStorageRoot());")
        self.assertEqual(setup.index("mapTransferHttp.", pin), bind)
        for use in ("mapTransferHttp.setOperationDeviceID(",
                    "mapTransferHttp.observeBootSelection(",
                    "mapTransferHttp.configure(8080, &deviceTransferHttp);"):
            self.assertLess(bind, setup.index(use), use)
        for owner in ("ride_diagnostics::begin(", "MapTransferInstaller mapInstaller(",
                      "mapTransferHttp.configure(", "startUserInterface();"):
            self.assertLess(pin, setup.index(owner), owner)
        # The interface sizes the map view and builds LVGL without map I/O.
        interface = main[main.index("static void startUserInterface()"):
                         main.index("void setup()")]
        for step in ("mapView.initMap(", "initLVGL();"):
            self.assertIn(step, interface)
        for storage_use in ("storage.", "mapInstaller", "activateVectorMapFolder",
                            "bleNavServer"):
            self.assertNotIn(storage_use, interface)
        gate = setup.index("if (!storage.mapStorageAvailable()) {")
        recovery = setup.index("mapInstaller.recoverInterruptedActivation()")
        self.assertLess(gate, setup.index("} else {", gate))
        self.assertLess(setup.index("} else {", gate), recovery)
        self.assertIn('"map_storage_unavailable"', setup[gate:recovery])

    def test_map_download_entry_only_validates_the_boot_card(self):
        ble = source("lib/ble_navigation/ble_navigation.cpp")
        entry = ble[ble.index("case ble_transfer::Action::EnableMap: {"):
                    ble.index("case ble_transfer::Action::EnableFirmware: {")]
        self.assertIn("mapStorageWork.request(map_status_work::Kind::Entry", entry)
        self.assertNotIn("storage.", entry)
        self.assertNotIn("refreshStreamStorageCapability", entry)
        _, entry = map_entry()
        self.assertIn("storage.ensureSdMounted()", entry)
        self.assertNotIn("beginStorageTransition", entry)
        self.assertNotIn("initSD", entry)
        self.assertIn("restart", entry)
        status = ble[ble.index("readActiveMapStatusSnapshot() {"):
                     ble.index("map_transfer::ActiveMapSelection activeMap;",
                               ble.index("readActiveMapStatusSnapshot() {"))]
        self.assertLess(status.index("if (!storage.mapStorageAvailable())"),
                        status.index("MapTransferInstaller installer(storage.mapStorageRoot())"))


if __name__ == "__main__":
    unittest.main()
