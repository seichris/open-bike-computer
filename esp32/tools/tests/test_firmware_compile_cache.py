import tempfile
import subprocess
import sys
import unittest
import os
import shutil
from pathlib import Path
from unittest.mock import Mock, patch
import random

from build_firmware import _application_build_cache_identity
import configparser
import re

from device_registry import BOARD_FAMILIES
from firmware_compile_cache import (
    _prepend_include_paths,
    accelerate_include_paths,
    GNSS_PARSER_LIBRARIES,
    GNSS_RECEIVER_TARGETS,
    STACK_PROTECTED_LIBRARIES,
    is_gnss_receiver_environment,
    stack_protected_libraries,
    configure_metadata_identity,
    elf_section_names,
    elf_undefined_symbols,
    library_name,
    object_overrides,
    relocate_core_text,
    verify_no_exception_objects,
    verify_stack_protector_scope,
)
if __package__:
    from .elf_fixtures import write_elf_object
else:
    from elf_fixtures import write_elf_object


class FirmwareCompileCacheTests(unittest.TestCase):
    def test_include_merge_preserves_search_order_and_existing_duplicates(self):
        current = ["B", "A", "B"]
        added = ["X", "A", "Y", "X", "Z", "B"]
        self.assertEqual(_prepend_include_paths(current, added), ["Y", "X", "Z", *current])
        self.assertEqual(current, ["B", "A", "B"])
        self.assertEqual(added, ["X", "A", "Y", "X", "Z", "B"])
        for value in (None, [], "A", ("A",), [object()], [Path("X")]):
            self.assertIsNone(_prepend_include_paths(current, value))
            self.assertIsNone(_prepend_include_paths(value, added))

    def test_include_hook_matches_pinned_scons_and_preserves_flags(self):
        from SCons.Environment import Base

        env = Base(tools=[])
        original = Base.PrependUnique
        rng = random.Random(44)
        with patch.object(Base, "PrependUnique", original):
            stats = accelerate_include_paths()
            self.assertIs(accelerate_include_paths(), stats)
            for i in range(1000):
                current, added = ([str(rng.randrange(35)) for _ in range(rng.randrange(100))]
                                  for _ in range(2))
                values = {"CPPPATH": added, "LIBS": ["x", "y"], "LINKFLAGS": ["-lx", "-lx"]}
                def merge(function):
                    env.Replace(CPPPATH=current[:], LIBS=["x"], LINKFLAGS=[])
                    function(env, delete_existing=(i % 5 == 0), **values)
                    return [env[key][:] for key in values]

                self.assertEqual(merge(original), merge(Base.PrependUnique))
            self.assertGreater(stats["calls"], 0)

    def test_relocated_platformio_file_location_stays_a_raw_filesystem_path(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            origin = root / "producer"
            target = root / "consumer with a longer path"
            target.mkdir()
            metadata = target / ".piopm"
            metadata.write_text('{"uri":"file://' + str(origin / "platform-staging") + '"}')
            self.assertEqual(relocate_core_text(target, origin, target), 1)
            self.assertIn("file://" + str(target / "platform-staging"), metadata.read_text())
            self.assertNotIn("%20", metadata.read_text())

    @unittest.skipUnless(shutil.which("cc"), "host C compiler is unavailable")
    def test_compiler_clock_is_independent_of_commit_epoch_and_source_mtime(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory).resolve()
            env = Mock()
            env.subst.side_effect = {"$PROJECT_DIR": str(project), "$PIOENV": "WAVESHARE_AMOLED_175"}.__getitem__
            configure_metadata_identity(env, "a" * 40, "2026-10-01T00:00:00Z")
            clock = project / ".pio/open-bike-build/build-identity/WAVESHARE_AMOLED_175/firmware_compile_clock.h"
            source = project / "clock.c"
            source.write_text('const char *clock = __DATE__ " " __TIME__ " " __TIMESTAMP__;\n')
            outputs = []
            for epoch in (0, 1790859494):
                os.utime(source, (epoch, epoch))
                result = subprocess.run(
                    [shutil.which("cc"), "-E", "-P", "-Werror=date-time", "-include", str(clock), str(source)],
                    env={**os.environ, "SOURCE_DATE_EPOCH": str(epoch)},
                    check=True, capture_output=True, text=True,
                )
                outputs.append(result.stdout)
            self.assertEqual(outputs[0], outputs[1])
            self.assertIn('"Jan  1 1970" " " "00:00:00"', outputs[0])

    def test_rebases_percent_encoded_package_urls(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            origin = root / "old producer"
            target = root / "new consumer"
            target.mkdir()
            metadata = target / ".piopm"
            metadata.write_text('{"uri":"' + (origin / "platform-staging").as_uri() + '"}')
            self.assertEqual(relocate_core_text(target, origin, target), 1)
            self.assertIn((target / "platform-staging").as_uri(), metadata.read_text())

    def test_relocated_python_launcher_executes_in_path_with_spaces_and_quotes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            origin = root / "producer"
            target = root / "consumer with 'quotes'"
            (target / "bin").mkdir(parents=True)
            (target / "bin/python").symlink_to(sys.executable)
            launcher = target / "bin/launch"
            launcher.write_text(f"#!{origin}/bin/python\nprint('relocated')\n")
            launcher.chmod(0o755)
            self.assertEqual(relocate_core_text(target, origin, target), 1)
            result = subprocess.run([str(launcher)], check=True, capture_output=True, text=True)
            self.assertEqual(result.stdout, "relocated\n")

    def test_source_commit_keeps_library_namespace_but_core_change_does_not(self):
        project = Path("/project")
        first = _application_build_cache_identity(project, "WAVESHARE_AMOLED_175", "a" * 40, "1" * 64)
        self.assertEqual(first, _application_build_cache_identity(project, "WAVESHARE_AMOLED_175", "b" * 40, "1" * 64))
        self.assertNotEqual(first, _application_build_cache_identity(project, "WAVESHARE_AMOLED_175", "a" * 40, "2" * 64))

    def test_gfx_library_objects_compile_without_exceptions(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory).resolve()
            env = Mock()
            substitutions = {"$PROJECT_DIR": str(project), "$PIOENV": "WAVESHARE_AMOLED_175"}
            env.subst.side_effect = lambda value: substitutions.get(value, value)
            flags = {
                "CXXFLAGS": ["-std=gnu++2b", "-fexceptions", "-fno-rtti"],
                "CCFLAGS": ["-Os", ("-include", "include/nimble_connection_config.h"), "-fstack-protector", "-fexceptions"],
            }
            env.get.side_effect = lambda name, default=None: flags.get(name, default)
            configure_metadata_identity(env, "a" * 40, "2026-10-01T00:00:00Z")
            callback = env.AddBuildMiddleware.call_args.args[0]
            env.Object.return_value = [Mock()]
            libdeps = project / ".pio/open-bike-build/platformio/WAVESHARE_AMOLED_175/libdeps/WAVESHARE_AMOLED_175"
            gfx = Mock()
            gfx.srcnode.return_value.get_abspath.return_value = str(libdeps / "GFX Library for Arduino/src/Arduino_GFX.cpp")
            self.assertIs(callback(env, gfx), env.Object.return_value[0])
            # Both flag lists lose -fexceptions; the overrides go last, after $CCFLAGS.
            # GFX is outside the protected set, so it also loses the stack protector.
            self.assertEqual(env.Object.call_args.kwargs, {
                "CXXFLAGS": ["-std=gnu++2b", "-fno-rtti"],
                "CCFLAGS": ["-Os", ("-include", "include/nimble_connection_config.h"), "-fno-exceptions", "-fno-stack-protector"],
            })
            # A protected library keeps the framework flags untouched.
            node = Mock()
            node.srcnode.return_value.get_abspath.return_value = str(libdeps / "NimBLE-Arduino/src/NimBLEDevice.cpp")
            callback(env, node)
            self.assertEqual(env.Object.call_args.kwargs, {})
            # Other objects keep exceptions but lose the stack protector, C sources included.
            for relative in ("lib/gui/src/mainScr.cpp", "GFX Library for Arduino/src/font.c"):
                node = Mock()
                node.srcnode.return_value.get_abspath.return_value = str((libdeps if not relative.startswith("lib/") else project) / relative)
                callback(env, node)
                self.assertEqual(env.Object.call_args.kwargs, {
                    "CXXFLAGS": ["-std=gnu++2b", "-fexceptions", "-fno-rtti"],
                    "CCFLAGS": ["-Os", ("-include", "include/nimble_connection_config.h"), "-fexceptions", "-fno-stack-protector"],
                }, relative)

    def test_library_identity_comes_from_the_library_root_only(self):
        store = ".pio/open-bike-build/platformio/ENV"
        self.assertEqual(library_name(("lib", "map_transfer", "map_transfer.cpp")), "map_transfer")
        self.assertEqual(library_name((*store.split("/"), "libdeps", "ENV", "NimBLE-Arduino", "src", "NimBLEDevice.cpp")), "NimBLE-Arduino")
        self.assertEqual(library_name((*store.split("/"), "packages", "framework-arduinoespressif32", "libraries", "WiFi", "src", "WiFi.cpp")), "WiFi")
        self.assertEqual(library_name(("lib306", "GFX Library for Arduino", "display", "Arduino_CO5300.cpp.o")), "GFX Library for Arduino")
        self.assertEqual(library_name((".pio", "open-bike-build", "platformio", "ENV", "packages", "framework-arduinoespressif32", "libraries", "Network", "src", "NetworkClient.cpp.o")), "Network")
        for parts in (("src", "main.cpp"), ("src", "main.cpp.o"), ("FrameworkArduino", "HardwareSerial.cpp.o"),
                      (*store.split("/"), "packages", "framework-arduinoespressif32", "cores", "esp32", "Esp.cpp"),
                      ("maps", "lib"), ("lib",)):
            self.assertIsNone(library_name(parts), parts)

    def test_stack_protector_stays_on_input_parsing_libraries_only(self):
        env = Mock()
        flags = {"CXXFLAGS": ["-std=gnu++2b"], "CCFLAGS": ["-Os", "-fstack-protector"]}
        env.get.side_effect = lambda name, default=None: flags.get(name, default)
        # The checkout lives under directories named after protected libraries;
        # those ancestors must never make an object count as protected.
        project = Path("/srv/maps/WiFi/project")
        store = project / ".pio/open-bike-build/platformio/ENV"
        for library in STACK_PROTECTED_LIBRARIES:
            self.assertEqual(object_overrides(env, project / "lib" / library / "src/parser.cpp", project), {}, library)
            self.assertEqual(object_overrides(env, store / "libdeps/ENV" / library / "src/host.c", project), {}, library)
            self.assertEqual(object_overrides(env, store / "packages/framework-arduinoespressif32/libraries" / library / "src/lib.cpp", project), {}, library)
        without = {"CXXFLAGS": ["-std=gnu++2b"], "CCFLAGS": ["-Os", "-fno-stack-protector"]}
        for source in ("src/main.cpp", "lib/gui/src/mainScr.cpp", "lib/power/power.c", "lib/images/src/navup.c",
                       ".pio/open-bike-build/platformio/ENV/packages/framework-arduinoespressif32/cores/esp32/HardwareSerial.cpp",
                       ".pio/open-bike-build/platformio/ENV/packages/framework-arduinoespressif32/libraries/Wire/src/Wire.cpp"):
            self.assertEqual(object_overrides(env, project / source, project), without, source)
        # Assembly sources and headers are left alone.
        for source in ("src/https_server.crt.S", "lib/gui/src/gui.h"):
            self.assertEqual(object_overrides(env, project / source, project), {}, source)

    def test_stack_protector_scope_is_verified_from_symbol_tables(self):
        with tempfile.TemporaryDirectory() as directory:
            # The build directory sits under a directory named like a protected library.
            build_dir = Path(directory).resolve() / "maps" / ".pio/build/WAVESHARE_AMOLED_175_PRODUCTION"
            with self.assertRaisesRegex(RuntimeError, "without any built object"):
                verify_stack_protector_scope(build_dir)
            for library in STACK_PROTECTED_LIBRARIES:
                write_elf_object(build_dir / f"lib0a1/{library}/{library}.cpp.o", (".text",), ("__stack_chk_fail", "__stack_chk_guard"))
                write_elf_object(build_dir / f"lib0a1/{library}/helper.cpp.o", (".text",))
            write_elf_object(build_dir / "src/main.cpp.o", (".text",), ("memcpy",))
            write_elf_object(build_dir / "FrameworkArduino/HardwareSerial.cpp.o", (".text",))
            write_elf_object(build_dir / "lib306/GFX Library for Arduino/Arduino_GFX.cpp.o", (".text",))
            # Framework libraries are mirrored under their package path in the build directory.
            framework = build_dir / ".pio/open-bike-build/platformio/ENV/packages/framework-arduinoespressif32/libraries"
            write_elf_object(framework / "Wire/src/Wire.cpp.o", (".text",))
            write_elf_object(framework / "WiFi/src/WiFi.cpp.o", (".text",), ("__stack_chk_fail",))
            counts = verify_stack_protector_scope(build_dir)
            self.assertEqual(counts, {
                "protectedLibraries": len(STACK_PROTECTED_LIBRARIES),
                "protectedObjects": 2 * len(STACK_PROTECTED_LIBRARIES) + 1,
                "guardedObjects": len(STACK_PROTECTED_LIBRARIES) + 1,
                "unprotectedObjects": 4,
                "guardedByLibrary": ",".join(
                    f"{library}:{2 if library == 'WiFi' else 1}/{3 if library == 'WiFi' else 2}"
                    for library in sorted(STACK_PROTECTED_LIBRARIES)
                ),
            })
            self.assertEqual(sorted(elf_undefined_symbols(build_dir / "lib0a1/maps/maps.cpp.o")), ["__stack_chk_fail", "__stack_chk_guard"])
            # An unprotected object that still imports the canary fails the build.
            write_elf_object(build_dir / "lib1c8/gui/mainScr.cpp.o", (".text",), ("__stack_chk_fail",))
            with self.assertRaisesRegex(RuntimeError, r"outside the protected libraries still use the stack protector: lib1c8/gui/mainScr\.cpp\.o"):
                verify_stack_protector_scope(build_dir)
            (build_dir / "lib1c8/gui/mainScr.cpp.o").unlink()
            # A protected library whose objects lost the canary fails the build.
            write_elf_object(build_dir / "lib0a1/maps/maps.cpp.o", (".text",))
            with self.assertRaisesRegex(RuntimeError, "no longer import the stack canary: maps"):
                verify_stack_protector_scope(build_dir)
            # A protected library with no object at all fails the build.
            shutil.rmtree(build_dir / "lib0a1/maps")
            with self.assertRaisesRegex(RuntimeError, "without any built object: maps"):
                verify_stack_protector_scope(build_dir)

    def test_gnss_parser_keeps_the_strong_stack_protector_on_receiver_boards_only(self):
        project = Path("/srv/project")
        store = project / ".pio/open-bike-build/platformio/ENV"
        sources = {
            "NeoGPS": store / "libdeps/ENV/NeoGPS/src/NMEAGPS.cpp",
            "position_source": project / "lib/position_source/gnss_receiver.cpp",
        }

        def overrides(environment, source):
            env = Mock()
            flags = {"CXXFLAGS": ["-std=gnu++2b"], "CCFLAGS": ["-Os", "-fstack-protector"], "PIOENV": environment}
            env.get.side_effect = lambda name, default=None: flags.get(name, default)
            return object_overrides(env, source, project)

        self.assertEqual(set(sources), GNSS_PARSER_LIBRARIES)
        for environment in ("WAVESHARE_AMOLED_175_GNSS", "WAVESHARE_AMOLED_175_GNSS_PRODUCTION",
                            "WAVESHARE_AMOLED_175_GNSS_REMOTE_DEBUG"):
            self.assertTrue(is_gnss_receiver_environment(environment), environment)
            self.assertEqual(stack_protected_libraries(environment), STACK_PROTECTED_LIBRARIES | GNSS_PARSER_LIBRARIES)
            for library, source in sources.items():
                self.assertEqual(overrides(environment, source), {
                    "CXXFLAGS": ["-std=gnu++2b"],
                    "CCFLAGS": ["-Os", "-fstack-protector-strong"],
                }, (environment, library))
            # The rest of the receiver board's input parsers keep the Arduino default.
            self.assertEqual(overrides(environment, project / "lib/maps/src/mapBlock.cpp"), {})
            self.assertEqual(overrides(environment, project / "lib/gps/gps.cpp")["CCFLAGS"][-1], "-fno-stack-protector")
        # Without a receiver nothing feeds the parser: it builds unprotected, as before.
        for environment in ("WAVESHARE_AMOLED_175", "WAVESHARE_AMOLED_175_PRODUCTION", "WAVESHARE_AMOLED_206",
                            "WAVESHARE_EPAPER_397_PRODUCTION", "WAVESHARE_AMOLED_175_GNSSX", None):
            self.assertFalse(is_gnss_receiver_environment(environment), environment)
            self.assertEqual(stack_protected_libraries(environment), STACK_PROTECTED_LIBRARIES)
            for library, source in sources.items():
                self.assertEqual(overrides(environment, source)["CCFLAGS"], ["-Os", "-fno-stack-protector"], (environment, library))

    def test_gnss_receiver_targets_match_the_board_files_and_profiles(self):
        project = Path(__file__).resolve().parents[2]
        fitted = set()
        boards = {board.stem.upper(): board for board in (project / "lib/board/boards").glob("*.hpp")}
        self.assertLessEqual(BOARD_FAMILIES, set(boards))
        for family in sorted(BOARD_FAMILIES):
            match = re.search(r"^#define BOARD_GNSS_FITTED ([01])$", boards[family].read_text(encoding="utf-8"), re.MULTILINE)
            self.assertIsNotNone(match, family)
            if match.group(1) == "1":
                fitted.add(family)
        self.assertEqual(fitted, set(GNSS_RECEIVER_TARGETS))
        # A target's profiles are recognised by name, so no other board family
        # may extend a receiver target's name.
        self.assertLessEqual(GNSS_RECEIVER_TARGETS, BOARD_FAMILIES)
        for target in GNSS_RECEIVER_TARGETS:
            self.assertEqual([family for family in BOARD_FAMILIES if family.startswith(target + "_")], [])
        # Every profile that builds a receiver board's firmware target is named after it.
        config = configparser.ConfigParser(interpolation=None)
        config.read(project / "platformio.ini")

        def firmware_target(section):
            while True:
                if config.has_option(section, "custom_firmware_target"):
                    return config.get(section, "custom_firmware_target").strip()
                if not config.has_option(section, "extends"):
                    return None
                parent = config.get(section, "extends").strip()
                section = parent if config.has_section(parent) else f"env:{parent}"

        receiver_profiles = 0
        for section in config.sections():
            if not section.startswith("env:"):
                continue
            environment = section[len("env:"):]
            receiver = firmware_target(section) in GNSS_RECEIVER_TARGETS
            self.assertEqual(is_gnss_receiver_environment(environment), receiver, environment)
            receiver_profiles += int(receiver)
        self.assertGreater(receiver_profiles, 0)

    def test_gnss_parser_objects_must_carry_the_canary(self):
        protected = stack_protected_libraries("WAVESHARE_AMOLED_175_GNSS_PRODUCTION")
        with tempfile.TemporaryDirectory() as directory:
            build_dir = Path(directory).resolve() / ".pio/build/WAVESHARE_AMOLED_175_GNSS_PRODUCTION"
            for library in STACK_PROTECTED_LIBRARIES:
                write_elf_object(build_dir / f"lib0a1/{library}/{library}.cpp.o", (".text",), ("__stack_chk_fail",))
            neogps = build_dir / "lib689/NeoGPS"
            receiver = build_dir / "libcf6/position_source"
            write_elf_object(neogps / "NeoTime.cpp.o", (".text",), ("__stack_chk_fail",))
            write_elf_object(neogps / "NMEAGPS.cpp.o", (".text",))
            write_elf_object(receiver / "gnss_receiver.cpp.o", (".text",), ("__stack_chk_guard",))
            write_elf_object(receiver / "position_source.cpp.o", (".text",))
            # The plain receiver-less scope rejects the guarded parser objects.
            with self.assertRaisesRegex(RuntimeError, "outside the protected libraries still use the stack protector: lib689/NeoGPS/NeoTime"):
                verify_stack_protector_scope(build_dir)
            # A guarded helper does not stand in for the unguarded parser.
            with self.assertRaisesRegex(RuntimeError, r"parser objects without the stack canary: NeoGPS/NMEAGPS\.cpp\.o$"):
                verify_stack_protector_scope(build_dir, protected)
            write_elf_object(neogps / "NMEAGPS.cpp.o", (".text",), ("__stack_chk_fail",))
            counts = verify_stack_protector_scope(build_dir, protected)
            self.assertEqual(counts["protectedLibraries"], len(STACK_PROTECTED_LIBRARIES) + 2)
            self.assertIn("NeoGPS:2/2,", counts["guardedByLibrary"])
            self.assertIn("position_source:1/2", counts["guardedByLibrary"])
            # A parser object that was not built at all fails too.
            (receiver / "gnss_receiver.cpp.o").unlink()
            write_elf_object(receiver / "position_source.cpp.o", (".text",), ("__stack_chk_fail",))
            with self.assertRaisesRegex(RuntimeError, r"parser objects without the stack canary: position_source/gnss_receiver\.cpp\.o \(not built\)"):
                verify_stack_protector_scope(build_dir, protected)

    def test_no_exception_objects_are_verified_from_their_section_tables(self):
        with tempfile.TemporaryDirectory() as directory:
            build_dir = Path(directory).resolve()
            gfx = build_dir / "lib306/GFX Library for Arduino"
            with self.assertRaisesRegex(RuntimeError, "no objects"):
                verify_no_exception_objects(build_dir)
            write_elf_object(gfx / "Arduino_GFX.cpp.o", (".text", ".literal", ".rela.text", ".symtab", ".strtab"))
            write_elf_object(gfx / "display/Arduino_CO5300.cpp.o", (".text.draw", ".rodata", ".debug_info"))
            self.assertEqual(verify_no_exception_objects(build_dir), 2)
            self.assertEqual(elf_section_names(gfx / "Arduino_GFX.cpp.o"),
                             ["", ".text", ".literal", ".rela.text", ".symtab", ".strtab", ".shstrtab"])
            # An unrelated library keeps its tables without failing the check.
            write_elf_object(build_dir / "lib123/NimBLE-Arduino/NimBLEDevice.cpp.o", (".text", ".eh_frame"))
            self.assertEqual(verify_no_exception_objects(build_dir), 2)
            write_elf_object(gfx / "databus/Arduino_ESP32QSPI.cpp.o", (".text", ".eh_frame", ".rela.eh_frame"))
            with self.assertRaisesRegex(RuntimeError, r"exception tables: lib306/GFX Library for Arduino/databus/Arduino_ESP32QSPI\.cpp\.o"):
                verify_no_exception_objects(build_dir)
            write_elf_object(gfx / "databus/Arduino_ESP32QSPI.cpp.o", (".text", ".gcc_except_table.fn", ".literal"))
            with self.assertRaisesRegex(RuntimeError, "exception tables"):
                verify_no_exception_objects(build_dir)
            (gfx / "databus/Arduino_ESP32QSPI.cpp.o").write_bytes(b"not an object")
            with self.assertRaisesRegex(ValueError, "not a 32-bit little-endian ELF"):
                verify_no_exception_objects(build_dir)

    def test_identity_header_changes_only_metadata_compilation(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory).resolve()
            env = Mock()
            env.subst.side_effect = {"$PROJECT_DIR": str(project), "$PIOENV": "WAVESHARE_AMOLED_175"}.__getitem__
            configure_metadata_identity(env, "a" * 40, "2026-10-01T00:00:00Z")
            callback = env.AddBuildMiddleware.call_args.args[0]
            metadata = Mock()
            metadata.srcnode.return_value.get_abspath.return_value = str(project / "lib/firmware_metadata/firmware_metadata.cpp")
            unrelated = Mock()
            unrelated.srcnode.return_value.get_abspath.return_value = str(project / "lib/lvgl/lvgl.cpp")
            env.Object.return_value = [Mock()]
            self.assertIs(callback(env, unrelated), env.Object.return_value[0])
            env.Depends.assert_called_once_with(env.Object.return_value, [
                str(project / ".pio/open-bike-build/build-identity/WAVESHARE_AMOLED_175/firmware_compile_clock.h"),
                str(project / "lib/lvgl/lv_conf.h"),
            ])
            env.Clone.assert_not_called()
            env.Clone.return_value.Object.return_value = [Mock()]
            self.assertIs(callback(env, metadata), env.Clone.return_value.Object.return_value[0])
            clone = env.Clone.return_value
            # The metadata object is outside the protected set, so the identity
            # environment also drops the stack protector.
            self.assertEqual(clone.Object.call_args.kwargs, {"CXXFLAGS": [], "CCFLAGS": ["-fno-stack-protector"]})
            self.assertEqual(clone.Depends.call_count, 2)
            header = Path(clone.Depends.call_args.args[1])
            before = header.read_text()
            configure_metadata_identity(env, "b" * 40, "2026-10-02T00:00:00Z")
            after = header.read_text()
            self.assertIn("a" * 40, before)
            self.assertNotIn("a" * 40, after)
            self.assertIn("b" * 40, after)
            self.assertIn("2026-10-02T00:00:00Z", after)

    @unittest.skipUnless(shutil.which("cc"), "host C compiler is unavailable")
    def test_macro_included_configuration_invalidates_warm_scons_objects(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory).resolve()
            config = project / "lib/lvgl/lv_conf.h"
            config.parent.mkdir(parents=True)
            config.write_text("#define LV_MEM_SIZE (96 * 1024U)\n")
            (project / "probe.c").write_text('''#include <stdio.h>
#define STR_(x) #x
#define STR(x) STR_(x)
#include STR(LV_CONF_PATH)
int main(void) { printf("%u\\n", LV_MEM_SIZE); }
''')
            tools = Path(__file__).resolve().parents[1]
            (project / "SConstruct").write_text(f'''
import sys
sys.path.insert(0, {str(tools)!r})
from firmware_compile_cache import configure_metadata_identity
env = Environment()
env["PROJECT_DIR"] = Dir(".").abspath
env["PIOENV"] = "WAVESHARE_AMOLED_175"
env.Append(CPPDEFINES=[("LV_CONF_PATH", {str(config)!r})])
callbacks = []
env.AddMethod(lambda self, callback: callbacks.append(callback), "AddBuildMiddleware")
configure_metadata_identity(env, ARGUMENTS.get("commit", "a" * 40), "2026-10-01T00:00:00Z")
env.CacheDir("objects-cache")
obj = callbacks[0](env, File("probe.c"))
env.Program("probe", [obj])
''')
            command = [sys.executable, "-c", "from SCons.Script import main; main()", "-Q"]

            def build(expected, *, commit="a" * 40):
                result = subprocess.run(command + ["commit=" + commit], cwd=project,
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                output = subprocess.check_output([str(project / "probe")], text=True)
                self.assertEqual(int(output), expected)
                return result.stdout

            build(96 * 1024)
            config.write_text("#define LV_MEM_SIZE (192 * 1024U)\n")
            build(192 * 1024)
            # Reuse both versions from the object cache without clearing it.
            for kib in (96, 192):
                config.write_text(f"#define LV_MEM_SIZE ({kib} * 1024U)\n")
                (project / "probe.o").unlink()
                (project / "probe").unlink()
                self.assertIn("from cache", build(kib * 1024))
            before = (project / "probe.o").stat().st_mtime_ns
            build(192 * 1024, commit="b" * 40)
            self.assertEqual(before, (project / "probe.o").stat().st_mtime_ns)

    def test_force_included_files_cover_platformio_and_direct_flag_forms(self):
        from firmware_compile_cache import force_included_files
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory).resolve()
            names = ["include/a.h", "b.h", "c.h", "d.h", "e.h"]
            for name in names:
                (project / name).parent.mkdir(parents=True, exist_ok=True)
                (project / name).write_text("")

            class Env(dict):
                def subst(self, value):
                    return value

            env = Env(
                # PlatformIO pair, direct pair of strings, joined, -imacros, and
                # a missing file (never declared: SCons would fail the build).
                CCFLAGS=[("-include", "include/a.h"), "-Wall", "-include", str(project / "b.h"),
                         f"-include{project / 'c.h'}", ("-imacros", "d.h"), ("-include", "missing.h")],
                CFLAGS="-include e.h",
                CXXFLAGS=None,
            )
            self.assertEqual(force_included_files(env, project), [str(project / name) for name in names])

    @unittest.skipUnless(shutil.which("cc"), "host C compiler is unavailable")
    def test_force_included_header_invalidates_warm_scons_objects(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory).resolve()
            forced = project / "include/forced_config.h"
            forced.parent.mkdir(parents=True)
            (project / "lib/lvgl").mkdir(parents=True)
            (project / "lib/lvgl/lv_conf.h").write_text("")
            (project / "probe.c").write_text(
                '#include <stdio.h>\nint main(void) { printf("%d\\n", FORCED_LIMIT); }\n')
            tools = Path(__file__).resolve().parents[1]
            (project / "SConstruct").write_text(f'''
import sys
sys.path.insert(0, {str(tools)!r})
from firmware_compile_cache import configure_metadata_identity
env = Environment()
env["PROJECT_DIR"] = Dir(".").abspath
env["PIOENV"] = "WAVESHARE_AMOLED_175"
# Like a PlatformIO build flag; SCons' scanner never reads compiler flags.
env.MergeFlags("-include include/forced_config.h")
callbacks = []
env.AddMethod(lambda self, callback: callbacks.append(callback), "AddBuildMiddleware")
configure_metadata_identity(env, "a" * 40, "2026-10-01T00:00:00Z")
env.CacheDir("objects-cache")
obj = callbacks[0](env, File("probe.c"))
env.Program("probe", [obj])
''')
            command = [sys.executable, "-c", "from SCons.Script import main; main()", "-Q"]

            def build(limit):
                forced.write_text(f"#define FORCED_LIMIT {limit}\n")
                result = subprocess.run(command, cwd=project, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                output = subprocess.check_output([str(project / "probe")], text=True)
                self.assertEqual(int(output), limit)
                return result.stdout

            build(1)
            build(3)
            # Reuse both versions from the object cache without clearing it.
            for limit in (1, 3):
                (project / "probe.o").unlink()
                (project / "probe").unlink()
                self.assertIn("from cache", build(limit))

    def test_symlinked_identity_header_is_rejected_without_touching_target(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory).resolve()
            env = Mock()
            env.subst.side_effect = {"$PROJECT_DIR": str(project), "$PIOENV": "WAVESHARE_AMOLED_175"}.__getitem__
            header = project / ".pio/open-bike-build/build-identity/WAVESHARE_AMOLED_175/firmware_identity.h"
            header.parent.mkdir(parents=True)
            outside = project / "outside"
            outside.write_text("preserved")
            header.symlink_to(outside)
            with self.assertRaisesRegex(RuntimeError, "unsafe firmware identity"):
                configure_metadata_identity(env, "a" * 40, "time")
            self.assertEqual(outside.read_text(), "preserved")
